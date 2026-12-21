#import "NNStreamBridge.h"
#import <SystemConfiguration/SystemConfiguration.h>

#include "nnstream/protocol.hpp"
#include "nnstream/stats.hpp"
#include "nnstream/video_packetizer.hpp"

#include <arpa/inet.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <netdb.h>
#include <netinet/if_ether.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

uint64_t NowMicros() {
    using namespace std::chrono;
    return static_cast<uint64_t>(duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count());
}

bool SendAllFd(int fd, const void *buf, size_t len) {
    const auto *p = static_cast<const uint8_t *>(buf);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

bool RecvAllFd(int fd, void *buf, size_t len) {
    auto *p = static_cast<uint8_t *>(buf);
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        got += static_cast<size_t>(n);
    }
    return true;
}

bool ConnectTcpWithTimeout(int fd, const sockaddr_in &addr, int timeoutMs, int &outErrno) {
    const int origFlags = fcntl(fd, F_GETFL, 0);
    if (origFlags < 0) {
        outErrno = errno;
        return false;
    }
    if (fcntl(fd, F_SETFL, origFlags | O_NONBLOCK) < 0) {
        outErrno = errno;
        return false;
    }

    int rc = connect(fd, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr));
    if (rc == 0) {
        fcntl(fd, F_SETFL, origFlags);
        outErrno = 0;
        return true;
    }

    if (errno != EINPROGRESS) {
        outErrno = errno;
        fcntl(fd, F_SETFL, origFlags);
        return false;
    }

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    while (true) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            outErrno = ETIMEDOUT;
            fcntl(fd, F_SETFL, origFlags);
            return false;
        }
        const int remainMs = static_cast<int>(
            std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count());

        pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLOUT;
        int prc = poll(&pfd, 1, remainMs > 0 ? remainMs : 1);
        if (prc < 0) {
            if (errno == EINTR) continue;
            outErrno = errno;
            fcntl(fd, F_SETFL, origFlags);
            return false;
        }
        if (prc == 0) {
            outErrno = ETIMEDOUT;
            fcntl(fd, F_SETFL, origFlags);
            return false;
        }

        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) < 0) {
            outErrno = errno;
            fcntl(fd, F_SETFL, origFlags);
            return false;
        }
        fcntl(fd, F_SETFL, origFlags);
        outErrno = soErr;
        return soErr == 0;
    }
}

bool ResolveIpv4Address(const char *hostStr, uint16_t port, sockaddr_in &outAddr) {
    if (!hostStr || std::strlen(hostStr) == 0) {
        return false;
    }
    outAddr = {};
    outAddr.sin_family = AF_INET;
    outAddr.sin_port = htons(port);
    if (inet_pton(AF_INET, hostStr, &outAddr.sin_addr) == 1) {
        return true;
    }
    struct hostent *he = gethostbyname(hostStr);
    if (!he || !he->h_addr_list[0]) {
        return false;
    }
    std::memcpy(&outAddr.sin_addr, he->h_addr_list[0], sizeof(in_addr));
    return true;
}

bool IsValidUnicastMac(const uint8_t mac[6]) {
    bool allZero = true;
    bool allBroadcast = true;
    for (int i = 0; i < 6; ++i) {
        if (mac[i] != 0x00) allZero = false;
        if (mac[i] != 0xFF) allBroadcast = false;
    }
    if (allZero || allBroadcast) {
        return false;
    }
    // Reject multicast / group bit on the first octet.
    return (mac[0] & 0x01) == 0;
}

int HexNibble(char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return 10 + (ch - 'a');
    if (ch >= 'A' && ch <= 'F') return 10 + (ch - 'A');
    return -1;
}

bool ParseMacBytes(const char *str, uint8_t outMac[6]) {
    if (!str) return false;
    while (*str && std::isspace(static_cast<unsigned char>(*str))) {
        ++str;
    }
    std::string trimmed(str);
    while (!trimmed.empty() && std::isspace(static_cast<unsigned char>(trimmed.back()))) {
        trimmed.pop_back();
    }

    char hex[12]{};
    if (trimmed.size() == 12) {
        for (size_t i = 0; i < 12; ++i) {
            if (HexNibble(trimmed[i]) < 0) return false;
            hex[i] = trimmed[i];
        }
    } else if (trimmed.size() == 17) {
        const char sep = trimmed[2];
        if (sep != ':' && sep != '-') return false;
        size_t h = 0;
        for (size_t i = 0; i < 17; ++i) {
            if (i % 3 == 2) {
                if (trimmed[i] != sep) return false;
            } else {
                if (HexNibble(trimmed[i]) < 0) return false;
                hex[h++] = trimmed[i];
            }
        }
    } else {
        return false;
    }

    for (size_t i = 0; i < 6; ++i) {
        outMac[i] = static_cast<uint8_t>((HexNibble(hex[i * 2]) << 4) | HexNibble(hex[i * 2 + 1]));
    }
    return IsValidUnicastMac(outMac);
}

size_t RouteRoundUp(size_t len) {
    return len > 0 ? (1 + ((len - 1) | (sizeof(uint32_t) - 1))) : sizeof(uint32_t);
}

std::atomic<uint32_t> gProbeSeq{1};

uint16_t QueryLocalInterfaceMtuForSocket(int connectedSockFd) {
    if (connectedSockFd < 0) return 0;
    sockaddr_in localAddr{};
    socklen_t localLen = sizeof(localAddr);
    if (getsockname(connectedSockFd, reinterpret_cast<sockaddr *>(&localAddr), &localLen) != 0) {
        return 0;
    }

    struct ifaddrs *ifaddr = nullptr;
    if (getifaddrs(&ifaddr) != 0 || !ifaddr) {
        return 0;
    }

    uint16_t resultMtu = 0;
    for (struct ifaddrs *ifa = ifaddr; ifa != nullptr; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || !ifa->ifa_name || ifa->ifa_addr->sa_family != AF_INET) {
            continue;
        }
        const auto *sa = reinterpret_cast<const sockaddr_in *>(ifa->ifa_addr);
        if (sa->sin_addr.s_addr == localAddr.sin_addr.s_addr) {
            struct ifreq ifr{};
            std::strncpy(ifr.ifr_name, ifa->ifa_name, IFNAMSIZ - 1);
            if (ioctl(connectedSockFd, SIOCGIFMTU, &ifr) == 0 &&
                ifr.ifr_mtu >= 576 && ifr.ifr_mtu <= 65535) {
                resultMtu = static_cast<uint16_t>(ifr.ifr_mtu);
            }
            break;
        }
    }
    freeifaddrs(ifaddr);
    return resultMtu;
}

NNRouteInterfaceKind ClassifyInterfaceName(const char *ifName) {
    if (!ifName || ifName[0] == '\0') {
        return NNRouteInterfaceKindUnknown;
    }
    if (std::strncmp(ifName, "lo", 2) == 0) {
        return NNRouteInterfaceKindLoopback;
    }
    if (std::strncmp(ifName, "utun", 4) == 0 ||
        std::strncmp(ifName, "tun", 3) == 0 ||
        std::strncmp(ifName, "tap", 3) == 0 ||
        std::strncmp(ifName, "ipsec", 5) == 0 ||
        std::strncmp(ifName, "ppp", 3) == 0 ||
        std::strncmp(ifName, "wg", 2) == 0 ||
        std::strncmp(ifName, "gif", 3) == 0 ||
        std::strncmp(ifName, "stf", 3) == 0) {
        return NNRouteInterfaceKindTunnel;
    }

    static std::mutex cacheMutex;
    static std::unordered_map<std::string, NNRouteInterfaceKind> cache;
    static uint64_t lastRefreshUs = 0;
    constexpr uint64_t kCacheTtlUs = 30ULL * 1000ULL * 1000ULL;

    const std::string key(ifName);
    const uint64_t nowUs = NowMicros();
    {
        std::lock_guard<std::mutex> lock(cacheMutex);
        if (lastRefreshUs != 0 && nowUs < lastRefreshUs + kCacheTtlUs) {
            auto it = cache.find(key);
            if (it != cache.end()) {
                return it->second;
            }
        }
    }

    CFArrayRef ifaces = SCNetworkInterfaceCopyAll();
    if (!ifaces) {
        return NNRouteInterfaceKindUnknown;
    }

    std::unordered_map<std::string, NNRouteInterfaceKind> refreshed;
    const CFIndex count = CFArrayGetCount(ifaces);
    for (CFIndex i = 0; i < count; ++i) {
        auto iface = static_cast<SCNetworkInterfaceRef>(CFArrayGetValueAtIndex(ifaces, i));
        if (!iface) continue;
        CFStringRef bsdName = SCNetworkInterfaceGetBSDName(iface);
        if (!bsdName) continue;
        char bsdBuf[IFNAMSIZ]{};
        if (!CFStringGetCString(bsdName, bsdBuf, sizeof(bsdBuf), kCFStringEncodingUTF8) || bsdBuf[0] == '\0') {
            continue;
        }
        NNRouteInterfaceKind entryKind = NNRouteInterfaceKindUnknown;
        CFStringRef ifaceType = SCNetworkInterfaceGetInterfaceType(iface);
        if (ifaceType) {
            if (CFEqual(ifaceType, kSCNetworkInterfaceTypeIEEE80211)) {
                entryKind = NNRouteInterfaceKindWiFi;
            } else if (CFEqual(ifaceType, kSCNetworkInterfaceTypeEthernet) ||
                       CFEqual(ifaceType, kSCNetworkInterfaceTypeBond) ||
                       CFEqual(ifaceType, CFSTR("Bridge"))) {
                entryKind = NNRouteInterfaceKindEthernet;
            }
        }
        refreshed[std::string(bsdBuf)] = entryKind;
    }
    CFRelease(ifaces);

    std::lock_guard<std::mutex> lock(cacheMutex);
    cache = std::move(refreshed);
    lastRefreshUs = nowUs;
    auto it = cache.find(key);
    return (it != cache.end()) ? it->second : NNRouteInterfaceKindUnknown;
}

NNRouteInterfaceKind QueryRouteKindForConnectedSocket(int connectedSockFd) {
    if (connectedSockFd < 0) return NNRouteInterfaceKindUnknown;
    sockaddr_in localAddr{};
    socklen_t localLen = sizeof(localAddr);
    if (getsockname(connectedSockFd, reinterpret_cast<sockaddr *>(&localAddr), &localLen) != 0) {
        return NNRouteInterfaceKindUnknown;
    }

    struct ifaddrs *ifaddr = nullptr;
    if (getifaddrs(&ifaddr) != 0 || !ifaddr) {
        return NNRouteInterfaceKindUnknown;
    }

    NNRouteInterfaceKind result = NNRouteInterfaceKindUnknown;
    for (struct ifaddrs *ifa = ifaddr; ifa != nullptr; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || !ifa->ifa_name || ifa->ifa_addr->sa_family != AF_INET) {
            continue;
        }
        const auto *sa = reinterpret_cast<const sockaddr_in *>(ifa->ifa_addr);
        if (sa->sin_addr.s_addr == localAddr.sin_addr.s_addr) {
            result = ClassifyInterfaceName(ifa->ifa_name);
            break;
        }
    }
    freeifaddrs(ifaddr);
    return result;
}

nn::proto::StreamConfig ToProtoConfig(const NNStreamConfigC &c, uint16_t clientMtu) {
    nn::proto::StreamConfig cfg{};
    cfg.width = c.width;
    cfg.height = c.height;
    cfg.fps = c.fps;
    cfg.fec_percent = c.fecPercent;
    cfg.bitrate_kbps = c.bitrateKbps;
    cfg.codec = static_cast<uint8_t>(c.hdrEnabled ? nn::proto::CodecType::Hevc10BitHdr
                                                  : nn::proto::CodecType::Hevc8Bit);
    cfg.intra_refresh_frames = 30;
    cfg.client_mtu = clientMtu;
    cfg.flags = 0;
    if (c.hdrEnabled) cfg.flags |= nn::proto::kConfigHdrEnabled;
    if (c.useVirtualDisplay) {
        cfg.flags |= nn::proto::kConfigUseVirtualDisplay | nn::proto::kConfigExclusiveVirtualDisplay;
    }
    if (c.keepVirtualDisplayOnDisconnect) cfg.flags |= nn::proto::kConfigKeepVirtualDisplayOnDisconnect;
    if (c.localCursorEnabled) cfg.flags |= nn::proto::kConfigLocalCursorEnabled;
    if (c.audioEnabled) cfg.flags |= nn::proto::kConfigAudioEnabled;
    if (c.muteHostAudio) cfg.flags |= nn::proto::kConfigMuteHostAudio;
    if (c.gamepadEnabled) cfg.flags |= nn::proto::kConfigGamepadEnabled;
    if (c.clipboardSyncEnabled) cfg.flags |= nn::proto::kConfigClipboardSyncEnabled;
    return cfg;
}

} // namespace

@implementation NNStreamClientCore {
    std::atomic<bool> _running;
    std::atomic<bool> _connected;
    std::atomic<int> _tcpFd;
    std::atomic<int> _udpFd;
    sockaddr_in _serverUdpAddr;

    std::timed_mutex _tcpSendMutex;
    std::mutex _statsMutex;
    std::atomic<uint32_t> _inputSeq;
    std::atomic<uint32_t> _pingSeq;
    std::atomic<uint64_t> _lastIdrFeedbackUs;
    std::atomic<uint32_t> _consecutiveIdrRequests;
    std::atomic<uint64_t> _idrStallStartUs;
    std::atomic<uint16_t> _localRouteMtu;
    std::atomic<uint64_t> _sessionGen;

    nn::net::VideoDepacketizer _depacketizer;
    nn::stats::RollingStats _stats;

    std::thread _tcpRecvThread;
    std::thread _udpRecvThread;
    std::thread _pingThread;
    dispatch_queue_t _clipboardSendQueue;

    NSString *_serverGpuName;
    NNServerCapabilitiesC _serverCapabilities;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _running = false;
        _connected = false;
        _tcpFd = -1;
        _udpFd = -1;
        _inputSeq = 1;
        _pingSeq = 1;
        _lastIdrFeedbackUs = 0;
        _consecutiveIdrRequests = 0;
        _idrStallStartUs = 0;
        _localRouteMtu = 0;
        _sessionGen = 0;
        _clipboardSendQueue = dispatch_queue_create("com.nnstream.clipboard.send", DISPATCH_QUEUE_SERIAL);
        _serverGpuName = @"";
        _serverCapabilities = {false, false, false};
    }
    return self;
}

- (void)dealloc {
    [self disconnect];
}

- (BOOL)isConnected {
    return _connected.load();
}

- (NSString *)serverGpuName {
    return _serverGpuName;
}

- (NNServerCapabilitiesC)serverCapabilities {
    return _serverCapabilities;
}

- (BOOL)sendControlType:(nn::proto::ControlMsgType)type payload:(const void *)payload length:(uint32_t)len {
    return [self sendControlType:type flags:nn::proto::kControlFlagNone payload:payload length:len];
}

- (BOOL)sendControlType:(nn::proto::ControlMsgType)type
                  flags:(uint16_t)flags
                payload:(const void *)payload
                 length:(uint32_t)len {
    std::lock_guard<std::timed_mutex> lock(_tcpSendMutex);
    const int fd = _tcpFd.load();
    if (fd < 0) return NO;

    nn::proto::ControlHeader hdr{};
    hdr.magic = nn::proto::kMagic;
    hdr.msg_type = static_cast<uint16_t>(type);
    hdr.flags = flags;
    hdr.payload_len = len;
    if (!SendAllFd(fd, &hdr, sizeof(hdr))) {
        return NO;
    }
    if (len > 0 && payload != nullptr) {
        return SendAllFd(fd, payload, len) ? YES : NO;
    }
    return YES;
}

- (void)sendUdpPacketType:(nn::proto::UdpPacketType)type payload:(const void *)payload length:(uint16_t)len {
    const int udpFd = _udpFd.load();
    if (!_running.load() || udpFd < 0) return;
    uint8_t buf[sizeof(nn::proto::UdpHeader) + 256];
    if (len > 256) return;

    nn::proto::UdpHeader uh{};
    uh.magic = nn::proto::kMagic;
    uh.packet_type = static_cast<uint8_t>(type);
    uh.payload_len = len;
    std::memcpy(buf, &uh, sizeof(uh));
    if (len > 0 && payload != nullptr) {
        std::memcpy(buf + sizeof(uh), payload, len);
    }
    sendto(udpFd,
           buf,
           sizeof(uh) + len,
           0,
           reinterpret_cast<const sockaddr *>(&_serverUdpAddr),
           sizeof(_serverUdpAddr));
}

static bool IsChineseLocalePreferred() {
    NSString *pref = [[NSUserDefaults standardUserDefaults] stringForKey:@"nn.language"];
    if ([pref isEqualToString:@"zh-Hans"]) {
        return true;
    }
    if ([pref isEqualToString:@"en"]) {
        return false;
    }
    NSString *first = [[NSLocale preferredLanguages] firstObject];
    return first != nil && [[first lowercaseString] hasPrefix:@"zh"];
}

static NSString *LocText(NSString *zh, NSString *en) {
    return IsChineseLocalePreferred() ? zh : en;
}

- (BOOL)connectToHost:(NSString *)host
          controlPort:(uint16_t)controlPort
            mediaPort:(uint16_t)mediaPort
               config:(NNStreamConfigC)config
                error:(NSError **)outError {
    [self disconnect];
    _serverCapabilities = {false, false, false};

    const char *hostStr = [host UTF8String];
    if (!hostStr || std::strlen(hostStr) == 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:1
                                        userInfo:@{NSLocalizedDescriptionKey: LocText(@"主机 IP 地址为空", @"Host IP address is empty")}];
        }
        return NO;
    }

    sockaddr_in tcpAddr{};
    if (!ResolveIpv4Address(hostStr, controlPort, tcpAddr)) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:2
                                        userInfo:@{NSLocalizedDescriptionKey: LocText(@"无法解析主机地址", @"Unable to resolve host address")}];
        }
        return NO;
    }

    // 1. Open TCP control socket with TCP_NODELAY.
    const int tcpFd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (tcpFd < 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:3
                                        userInfo:@{NSLocalizedDescriptionKey: LocText(@"创建 TCP Socket 失败", @"Failed to create TCP socket")}];
        }
        return NO;
    }
    int one = 1;
    setsockopt(tcpFd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(tcpFd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    int connectErr = 0;
    if (!ConnectTcpWithTimeout(tcpFd, tcpAddr, 4000, connectErr)) {
        close(tcpFd);
        if (outError) {
            NSString *hint = nil;
            if (connectErr == EHOSTUNREACH || connectErr == EPERM) {
                hint = LocText(@"（macOS 拦截了局域网访问：请在 系统设置 → 隐私与安全性 → 本地网络 中允许 nnStream）",
                               @"(Blocked by macOS Local Network privacy: allow nnStream in System Settings → Privacy & Security → Local Network)");
            } else if (connectErr == ETIMEDOUT) {
                hint = LocText(@"（连接超时：请确认 IP 正确、Windows 宿主已启动且网络可达）",
                               @"(Connection timed out: verify the IP, that nnStream Host is running, and that the host is reachable)");
            } else {
                hint = LocText(@"（请确认 Windows 宿主已启动且端口已放行）",
                               @"(Make sure nnStream Host is running on Windows and TCP 48990 is allowed through the firewall)");
            }
            NSString *fmt = LocText(@"连接 %@:%u 失败 [%d: %s] %@", @"Failed to connect to %@:%u [%d: %s] %@");
            NSString *msg = [NSString stringWithFormat:fmt,
                             host, controlPort, connectErr, strerror(connectErr), hint];
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:4
                                        userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }

    // Keep 4s receive/send timeouts active throughout the ClientHello -> ServerHello handshake
    // so unreachable hosts behind a VPN/TUN proxy never hang forever.
    timeval tv{};
    tv.tv_sec = 4;
    setsockopt(tcpFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(tcpFd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    // 2. Open local UDP socket with 8MB receive buffer for 200Mbps 4K bursts.
    const int udpFd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (udpFd < 0) {
        close(tcpFd);
        return NO;
    }
    _tcpFd.store(tcpFd);
    int bufSize = 8 * 1024 * 1024;
    setsockopt(udpFd, SOL_SOCKET, SO_RCVBUF, &bufSize, sizeof(bufSize));
    setsockopt(udpFd, SOL_SOCKET, SO_SNDBUF, &bufSize, sizeof(bufSize));
    timeval udpTv{};
    udpTv.tv_sec = 0;
    udpTv.tv_usec = 50000; // 50ms timeout so _udpRecvThread wakes promptly on disconnect
    setsockopt(udpFd, SOL_SOCKET, SO_RCVTIMEO, &udpTv, sizeof(udpTv));

    sockaddr_in localUdp{};
    localUdp.sin_family = AF_INET;
    localUdp.sin_addr.s_addr = INADDR_ANY;
    localUdp.sin_port = 0; // Ephemeral local UDP port
    bind(udpFd, reinterpret_cast<sockaddr *>(&localUdp), sizeof(localUdp));

    socklen_t localLen = sizeof(localUdp);
    getsockname(udpFd, reinterpret_cast<sockaddr *>(&localUdp), &localLen);
    _udpFd.store(udpFd);
    const uint16_t localUdpPort = ntohs(localUdp.sin_port);

    _serverUdpAddr = tcpAddr;
    _serverUdpAddr.sin_port = htons(mediaPort);

    // 3. Handshake: ClientHello -> ServerHello (guarded by 4s socket timeout).
    nn::proto::ClientHello hello{};
    hello.protocol_version = nn::proto::kProtocolVersion;
    hello.client_udp_port = localUdpPort;
    hello.capabilities = nn::proto::kCapClipboardText;
    std::snprintf(hello.client_name, sizeof(hello.client_name), "nnStream-macOS");
    if (![self sendControlType:nn::proto::ControlMsgType::ClientHello payload:&hello length:sizeof(hello)]) {
        const int sendErr = errno;
        [self disconnect];
        if (outError) {
            NSString *fmt = LocText(@"发送握手请求失败 [%d: %s]", @"Failed to send handshake request [%d: %s]");
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:5
                                        userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:fmt, sendErr, strerror(sendErr)]}];
        }
        return NO;
    }

    nn::proto::ControlHeader respHdr{};
    nn::proto::ServerHello srvHello{};
    errno = 0;
    const bool gotHdr = RecvAllFd(tcpFd, &respHdr, sizeof(respHdr));
    const int hdrErr = errno;
    const bool validHdr = gotHdr &&
                          respHdr.magic == nn::proto::kMagic &&
                          respHdr.msg_type == static_cast<uint16_t>(nn::proto::ControlMsgType::ServerHello) &&
                          respHdr.payload_len == sizeof(srvHello);
    errno = 0;
    const bool gotBody = validHdr && RecvAllFd(tcpFd, &srvHello, sizeof(srvHello));
    const int bodyErr = errno;
    if (!gotBody) {
        const int recvErr = !gotHdr ? hdrErr : (!validHdr ? 0 : bodyErr);
        [self disconnect];
        if (outError) {
            NSString *msg = nil;
            if (recvErr == EAGAIN || recvErr == EWOULDBLOCK || recvErr == ETIMEDOUT) {
                msg = LocText(@"握手超时：目标主机无响应（请确认 Windows 宿主已启动，或检查代理/VPN 未劫持该 IP）",
                              @"Handshake timed out: host did not respond (verify nnStream Host is running and not intercepted by a VPN/TUN proxy)");
            } else if (gotHdr && !validHdr) {
                msg = LocText(@"握手失败：服务端协议版本不匹配", @"Handshake failed: host protocol version mismatch");
            } else {
                msg = LocText(@"握手失败：目标主机已关闭连接（请确认该 IP 运行着 nnStream 服务端）",
                              @"Handshake failed: host closed connection (verify nnStream Host is running at this IP)");
            }
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:5
                                        userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }

    // Clear receive timeout only after handshake succeeds so the background control loop blocks cleanly.
    tv.tv_sec = 0;
    setsockopt(tcpFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    _serverUdpAddr.sin_port = htons(srvHello.server_udp_port);
    _serverGpuName = [NSString stringWithUTF8String:srvHello.gpu_name] ?: @"Hardware GPU";
    _serverCapabilities.hasVirtualDisplayDriver = srvHello.has_virtual_display_driver != 0;
    _serverCapabilities.hasVigemDriver = srvHello.has_vigem_driver != 0;
    _serverCapabilities.supportsClipboardText = (srvHello.capabilities & nn::proto::kCapClipboardText) != 0;
    _serverCapabilities.hasVirtualAudioDriver = (srvHello.capabilities & nn::proto::kCapVirtualAudio) != 0;

    _depacketizer.Reset();
    {
        std::lock_guard<std::mutex> lock(_statsMutex);
        _stats.Reset();
    }
    _lastIdrFeedbackUs = 0;
    _consecutiveIdrRequests = 0;
    _idrStallStartUs = 0;
    _localRouteMtu = QueryLocalInterfaceMtuForSocket(tcpFd);
    _sessionGen.fetch_add(1);
    _running = true;
    _connected = true;

    // 4. Send initial UDP punch/ping so host immediately learns our UDP port.
    nn::proto::PingPacket ping{};
    ping.seq = _pingSeq++;
    ping.client_send_ts_us = NowMicros();
    [self sendUdpPacketType:nn::proto::UdpPacketType::Ping payload:&ping length:sizeof(ping)];

    // 5. Start background UDP receiver, TCP control receiver, and 1Hz ping timer.
    __weak NNStreamClientCore *weakSelf = self;
    _udpRecvThread = std::thread([weakSelf]() {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        NNStreamClientCore *strong = weakSelf;
        if (!strong) return;

        const int rxUdpFd = strong->_udpFd.load();
        if (rxUdpFd < 0) return;

        std::vector<uint8_t> buf(2048);
        size_t rxBytesAccum = 0;
        uint64_t lastRxFlushUs = NowMicros();
        auto flushRxBytes = [&](uint64_t nowUs) {
            if (rxBytesAccum > 0 && nowUs >= lastRxFlushUs + 25000ULL) {
                std::lock_guard<std::mutex> lock(strong->_statsMutex);
                strong->_stats.RecordUdpRxBytes(nowUs, rxBytesAccum);
                rxBytesAccum = 0;
                lastRxFlushUs = nowUs;
            }
        };
        auto idrReasonName = [](nn::net::IdrRequestReason r) -> const char * {
            switch (r) {
                case nn::net::IdrRequestReason::Prune: return "prune";
                case nn::net::IdrRequestReason::FrameGap: return "gap";
                case nn::net::IdrRequestReason::AwaitingIdr: return "awaiting_idr";
                default: return "none";
            }
        };

        while (strong->_running.load()) {
            ssize_t n = recv(rxUdpFd, buf.data(), buf.size(), 0);
            if (n < static_cast<ssize_t>(sizeof(nn::proto::UdpHeader))) {
                if (!strong->_running.load()) break;
                flushRxBytes(NowMicros());
                continue;
            }
            const uint64_t pktNowUs = NowMicros();
            nn::proto::UdpHeader uh{};
            std::memcpy(&uh, buf.data(), sizeof(uh));
            if (uh.magic != nn::proto::kMagic) continue;

            const auto ptype = static_cast<nn::proto::UdpPacketType>(uh.packet_type);
            if (ptype == nn::proto::UdpPacketType::VideoShard || ptype == nn::proto::UdpPacketType::AudioFrame) {
                rxBytesAccum += static_cast<size_t>(n);
                flushRxBytes(pktNowUs);
            }
            if (ptype == nn::proto::UdpPacketType::VideoShard) {
                auto res = strong->_depacketizer.PushDatagram(buf.data(), static_cast<size_t>(n));
                if (res.expected_data_shards > 0 || res.lost_data_shards > 0 ||
                    res.fec_recovered_stripes > 0 || res.dropped_frames > 0) {
                    std::lock_guard<std::mutex> lock(strong->_statsMutex);
                    strong->_stats.RecordPacketStats(pktNowUs,
                                                     res.expected_data_shards,
                                                     res.lost_data_shards,
                                                     res.fec_recovered_stripes,
                                                     res.dropped_frames);
                }
                if (res.request_idr) {
                    uint64_t expectedZero = 0;
                    strong->_idrStallStartUs.compare_exchange_strong(expectedZero, pktNowUs);
                    const uint32_t streak = strong->_consecutiveIdrRequests.load();
                    const uint64_t cooldownUs = (streak == 0) ? 200000ULL : ((streak == 1) ? 350000ULL : 600000ULL);
                    uint64_t prevUs = strong->_lastIdrFeedbackUs.load();
                    if (pktNowUs >= prevUs + cooldownUs &&
                        strong->_lastIdrFeedbackUs.compare_exchange_strong(prevUs, pktNowUs)) {
                        const uint32_t attempt = strong->_consecutiveIdrRequests.fetch_add(1) + 1;
                        double rxMbps = 0.0;
                        {
                            std::lock_guard<std::mutex> lock(strong->_statsMutex);
                            if (rxBytesAccum > 0) {
                                strong->_stats.RecordUdpRxBytes(pktNowUs, rxBytesAccum);
                                rxBytesAccum = 0;
                                lastRxFlushUs = pktNowUs;
                            }
                            rxMbps = strong->_stats.Snapshot(pktNowUs).rx_bitrate_mbps;
                        }
                        if (NNDiagnosticLogHandler diag = strong.onDiagnosticLog) {
                            NSString *msg = [NSString stringWithFormat:
                                @"[Diag] IDR request: reason=%s dropped_frame=%u pruned_idr=%d attempt=%u rx=%.1fMbps",
                                idrReasonName(res.idr_reason),
                                res.dropped_frame_id,
                                res.pruned_idr ? 1 : 0,
                                attempt,
                                rxMbps];
                            diag(msg);
                        }
                        nn::proto::VideoFeedbackPacket fb{};
                        fb.last_complete_frame_id = strong->_depacketizer.LastDeliveredFrameId();
                        fb.lost_frame_id = res.dropped_frame_id;
                        fb.request_idr = 1;
                        [strong sendUdpPacketType:nn::proto::UdpPacketType::VideoFeedback
                                          payload:&fb
                                           length:sizeof(fb)];
                        [strong requestIdr];
                    }
                }
                if (res.frame_ready) {
                    const uint64_t stallStartUs = strong->_idrStallStartUs.exchange(0);
                    const uint32_t attempts = strong->_consecutiveIdrRequests.exchange(0);
                    if (stallStartUs > 0 && pktNowUs >= stallStartUs) {
                        // Reset IDR cooldown after clean recovery so any subsequent genuine loss
                        // can request an IDR immediately instead of stalling for 200ms+.
                        strong->_lastIdrFeedbackUs.store(0);
                        if (NNDiagnosticLogHandler diag = strong.onDiagnosticLog) {
                            const double recoverMs = static_cast<double>(pktNowUs - stallStartUs) / 1000.0;
                            const BOOL isIdrFrame = (res.frame.frame_flags & nn::proto::kVideoFlagIdr) != 0;
                            NSString *msg = [NSString stringWithFormat:
                                @"[Diag] Video recovered: frame_id=%u is_idr=%d recover_ms=%.1f attempts=%u",
                                res.frame.frame_id,
                                isIdrFrame ? 1 : 0,
                                recoverMs,
                                attempts];
                            diag(msg);
                        }
                    }
                    NNVideoFrameHandler handler = strong.onVideoFrame;
                    if (handler) {
                        NSData *frameData = [NSData dataWithBytes:res.frame.data.data()
                                                           length:res.frame.data.size()];
                        const BOOL isIdr = (res.frame.frame_flags & nn::proto::kVideoFlagIdr) != 0;
                        const BOOL isHdr = (res.frame.frame_flags & nn::proto::kVideoFlagHdr10) != 0;
                        const double hostEncodeMs = static_cast<double>(res.frame.host_encode_10us) / 100.0;
                        handler(res.frame.frame_id, frameData, res.frame.capture_ts_us, hostEncodeMs, isIdr, isHdr);
                    }
                }
            } else if (ptype == nn::proto::UdpPacketType::AudioFrame &&
                       static_cast<size_t>(n) > sizeof(nn::proto::UdpHeader) + sizeof(nn::proto::AudioPacketHeader)) {
                nn::proto::AudioPacketHeader ah{};
                std::memcpy(&ah, buf.data() + sizeof(nn::proto::UdpHeader), sizeof(ah));
                NNAudioFrameHandler handler = strong.onAudioFrame;
                if (handler) {
                    const size_t hdrSize = sizeof(nn::proto::UdpHeader) + sizeof(nn::proto::AudioPacketHeader);
                    NSData *pcm = [NSData dataWithBytes:buf.data() + hdrSize
                                                 length:static_cast<size_t>(n) - hdrSize];
                    handler(ah.seq, ah.timestamp_us, pcm, ah.sample_rate, ah.channels, ah.format, NO);
                }
            } else if (ptype == nn::proto::UdpPacketType::Pong &&
                       static_cast<size_t>(n) == sizeof(nn::proto::UdpHeader) + sizeof(nn::proto::PingPacket)) {
                nn::proto::PingPacket pp{};
                std::memcpy(&pp, buf.data() + sizeof(nn::proto::UdpHeader), sizeof(pp));
                const uint64_t now = NowMicros();
                if (now >= pp.client_send_ts_us) {
                    const double rttMs = static_cast<double>(now - pp.client_send_ts_us) / 1000.0;
                    std::lock_guard<std::mutex> lock(strong->_statsMutex);
                    strong->_stats.RecordRtt(rttMs);
                }
            }
        }
    });

    _tcpRecvThread = std::thread([weakSelf]() {
        NNStreamClientCore *strong = weakSelf;
        if (!strong) return;

        const int rxTcpFd = strong->_tcpFd.load();
        if (rxTcpFd < 0) return;

        while (strong->_running.load()) {
            nn::proto::ControlHeader hdr{};
            if (!RecvAllFd(rxTcpFd, &hdr, sizeof(hdr))) {
                break;
            }
            if (hdr.magic != nn::proto::kMagic || hdr.payload_len > 4 * 1024 * 1024) {
                break;
            }
            std::vector<uint8_t> payload(hdr.payload_len);
            if (hdr.payload_len > 0 && !RecvAllFd(rxTcpFd, payload.data(), payload.size())) {
                break;
            }

            const auto msgType = static_cast<nn::proto::ControlMsgType>(hdr.msg_type);
            if (msgType == nn::proto::ControlMsgType::CursorShapeUpdate &&
                payload.size() >= sizeof(nn::proto::CursorShapeHeader)) {
                nn::proto::CursorShapeHeader ch{};
                std::memcpy(&ch, payload.data(), sizeof(ch));
                NSData *bitmap = nil;
                if (ch.has_bitmap && payload.size() > sizeof(ch)) {
                    bitmap = [NSData dataWithBytes:payload.data() + sizeof(ch)
                                            length:payload.size() - sizeof(ch)];
                }
                NNCursorShapeHandler handler = strong.onCursorShape;
                if (handler) {
                    handler(ch.visible != 0,
                            ch.has_bitmap != 0,
                            ch.width,
                            ch.height,
                            ch.hotspot_x,
                            ch.hotspot_y,
                            bitmap);
                }
            } else if (msgType == nn::proto::ControlMsgType::CursorPositionSync &&
                       payload.size() == sizeof(nn::proto::CursorPositionSync)) {
                nn::proto::CursorPositionSync cp{};
                std::memcpy(&cp, payload.data(), sizeof(cp));
                NNCursorPositionHandler handler = strong.onCursorPosition;
                if (handler) {
                    handler(cp.norm_x, cp.norm_y);
                }
            } else if (msgType == nn::proto::ControlMsgType::GamepadRumble &&
                       payload.size() == sizeof(nn::proto::GamepadRumble)) {
                nn::proto::GamepadRumble r{};
                std::memcpy(&r, payload.data(), sizeof(r));
                NNGamepadRumbleHandler handler = strong.onGamepadRumble;
                if (handler) {
                    handler(r.controller_index, r.large_motor, r.small_motor);
                }
            } else if (msgType == nn::proto::ControlMsgType::DisplayColorInfo &&
                       payload.size() == sizeof(nn::proto::DisplayColorInfo)) {
                nn::proto::DisplayColorInfo ci{};
                std::memcpy(&ci, payload.data(), sizeof(ci));
                NNDisplayColorInfoHandler handler = strong.onDisplayColorInfo;
                if (handler) {
                    handler(ci.sdr_white_nits, ci.max_luminance_nits, ci.hdr_active != 0);
                }
            } else if (msgType == nn::proto::ControlMsgType::ClipboardText &&
                       !payload.empty() &&
                       payload.size() <= nn::proto::kMaxClipboardTextBytes) {
                NSString *text = [[NSString alloc] initWithBytes:payload.data()
                                                          length:payload.size()
                                                        encoding:NSUTF8StringEncoding];
                if (text != nil && text.length > 0) {
                    NNClipboardTextHandler handler = strong.onClipboardText;
                    if (handler) {
                        handler(text);
                    }
                }
            }
        }

        if (strong->_running.exchange(false)) {
            strong->_connected = false;
            NNDisconnectHandler handler = strong.onDisconnected;
            if (handler) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    handler(LocText(@"与 Windows 宿主的连接已断开", @"Disconnected from Windows host"));
                });
            }
        }
    });

    _pingThread = std::thread([weakSelf]() {
        while (true) {
            std::this_thread::sleep_for(std::chrono::milliseconds(500));
            NNStreamClientCore *strong = weakSelf;
            if (!strong || !strong->_running.load()) break;
            nn::proto::PingPacket p{};
            p.seq = strong->_pingSeq++;
            p.client_send_ts_us = NowMicros();
            [strong sendUdpPacketType:nn::proto::UdpPacketType::Ping payload:&p length:sizeof(p)];
        }
    });

    // 6. Tell host to start streaming with user's configured resolution/FPS/bitrate/HDR.
    nn::proto::StreamConfig protoCfg = ToProtoConfig(config, _localRouteMtu.load());
    [self sendControlType:nn::proto::ControlMsgType::StartStream payload:&protoCfg length:sizeof(protoCfg)];
    return YES;
}

- (void)updateConfig:(NNStreamConfigC)config {
    if (!_connected.load()) return;
    nn::proto::StreamConfig protoCfg = ToProtoConfig(config, _localRouteMtu.load());
    [self sendControlType:nn::proto::ControlMsgType::UpdateConfig payload:&protoCfg length:sizeof(protoCfg)];
}

- (void)requestIdr {
    if (!_connected.load()) return;
    [self sendControlType:nn::proto::ControlMsgType::RequestIdr payload:nullptr length:0];
}

- (void)sendClipboardPayload:(NSData *)utf8 forSessionGen:(uint64_t)expectedGen {
    if (!_connected.load() || _sessionGen.load() != expectedGen) {
        return;
    }
    std::lock_guard<std::timed_mutex> lock(_tcpSendMutex);
    if (!_connected.load() || _sessionGen.load() != expectedGen) {
        return;
    }
    const int fd = _tcpFd.load();
    if (fd < 0) {
        return;
    }

    nn::proto::ControlHeader hdr{};
    hdr.magic = nn::proto::kMagic;
    hdr.msg_type = static_cast<uint16_t>(nn::proto::ControlMsgType::ClipboardText);
    hdr.flags = nn::proto::kControlFlagNone;
    hdr.payload_len = static_cast<uint32_t>(utf8.length);
    if (!SendAllFd(fd, &hdr, sizeof(hdr))) {
        return;
    }
    SendAllFd(fd, utf8.bytes, utf8.length);
}

- (void)sendClipboardText:(NSString *)text {
    if (!_connected.load() || !_serverCapabilities.supportsClipboardText || text == nil || text.length == 0) {
        return;
    }
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8 == nil || utf8.length == 0 || utf8.length > nn::proto::kMaxClipboardTextBytes) {
        return;
    }
    const uint64_t expectedGen = _sessionGen.load();
    __weak NNStreamClientCore *weakSelf = self;
    dispatch_async(_clipboardSendQueue, ^{
        NNStreamClientCore *strong = weakSelf;
        if (!strong) {
            return;
        }
        [strong sendClipboardPayload:utf8 forSessionGen:expectedGen];
    });
}

- (void)disconnect {
    [self disconnectWithForceRestoreDisplay:NO];
}

- (void)disconnectWithForceRestoreDisplay:(BOOL)forceRestoreDisplay {
    _sessionGen.fetch_add(1);
    if (_connected.exchange(false)) {
        const uint16_t flags = forceRestoreDisplay
                                   ? nn::proto::kControlFlagForceRestoreDisplay
                                   : nn::proto::kControlFlagNone;
        std::unique_lock<std::timed_mutex> sendLock(_tcpSendMutex, std::defer_lock);
        if (sendLock.try_lock_for(std::chrono::milliseconds(50))) {
            const int fd = _tcpFd.load();
            if (fd >= 0) {
                nn::proto::ControlHeader hdr{};
                hdr.magic = nn::proto::kMagic;
                hdr.msg_type = static_cast<uint16_t>(nn::proto::ControlMsgType::StopStream);
                hdr.flags = flags;
                hdr.payload_len = 0;
                SendAllFd(fd, &hdr, sizeof(hdr));
                shutdown(fd, SHUT_WR);
            }
            sendLock.unlock();
            if (fd >= 0) {
                // Allow the 12-byte StopStream header + FIN to flush before closing the socket.
                std::this_thread::sleep_for(std::chrono::milliseconds(30));
            }
        } else {
            // A background clipboard send is stalled in kernel send(); shut down the socket
            // immediately so the stalled send unblocks instead of freezing the UI for 4 seconds.
            const int fd = _tcpFd.load();
            if (fd >= 0) {
                shutdown(fd, SHUT_RDWR);
            }
        }
    }
    _running = false;

    const int activeTcpFd = _tcpFd.load();
    if (activeTcpFd >= 0) {
        shutdown(activeTcpFd, SHUT_RDWR);
    }

    if (_tcpRecvThread.joinable() && _tcpRecvThread.get_id() != std::this_thread::get_id()) {
        _tcpRecvThread.join();
    } else if (_tcpRecvThread.joinable()) {
        _tcpRecvThread.detach();
    }
    if (_udpRecvThread.joinable() && _udpRecvThread.get_id() != std::this_thread::get_id()) {
        _udpRecvThread.join();
    } else if (_udpRecvThread.joinable()) {
        _udpRecvThread.detach();
    }
    if (_pingThread.joinable() && _pingThread.get_id() != std::this_thread::get_id()) {
        _pingThread.join();
    } else if (_pingThread.joinable()) {
        _pingThread.detach();
    }

    {
        std::lock_guard<std::timed_mutex> sendLock(_tcpSendMutex);
        const int fd = _tcpFd.exchange(-1);
        if (fd >= 0) {
            close(fd);
        }
    }
    const int udpFd = _udpFd.exchange(-1);
    if (udpFd >= 0) {
        close(udpFd);
    }
}

+ (BOOL)sendForceRestoreDisplayToHost:(NSString *)host
                          controlPort:(uint16_t)controlPort
                            timeoutMs:(int)timeoutMs {
    const char *hostStr = [host UTF8String];
    sockaddr_in tcpAddr{};
    if (!ResolveIpv4Address(hostStr, controlPort, tcpAddr)) {
        return NO;
    }

    int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) {
        return NO;
    }
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    int connectErr = 0;
    if (!ConnectTcpWithTimeout(fd, tcpAddr, timeoutMs > 0 ? timeoutMs : 1000, connectErr)) {
        close(fd);
        return NO;
    }

    nn::proto::ControlHeader hdr{};
    hdr.magic = nn::proto::kMagic;
    hdr.msg_type = static_cast<uint16_t>(nn::proto::ControlMsgType::StopStream);
    hdr.flags = nn::proto::kControlFlagForceRestoreDisplay;
    hdr.payload_len = 0;

    const bool sent = SendAllFd(fd, &hdr, sizeof(hdr));
    if (sent) {
        shutdown(fd, SHUT_WR);
        pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        poll(&pfd, 1, 100);
    }
    close(fd);
    return sent ? YES : NO;
}

+ (BOOL)sendPowerAction:(NNPowerAction)action
                 toHost:(NSString *)host
            controlPort:(uint16_t)controlPort
                  force:(BOOL)force
              timeoutMs:(int)timeoutMs
                  error:(NSError **)outError {
    auto setErr = [&](NSInteger code, NSString *msg) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:code
                                        userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
    };

    if (action != NNPowerActionShutdown && action != NNPowerActionRestart) {
        setErr(1, LocText(@"不支持的电源操作", @"Unsupported power action"));
        return NO;
    }
    const bool isRestart = (action == NNPowerActionRestart);

    const char *hostStr = [host UTF8String];
    if (!hostStr || hostStr[0] == '\0') {
        setErr(1, LocText(@"主机 IP 地址为空", @"Host IP address is empty"));
        return NO;
    }

    sockaddr_in tcpAddr{};
    if (!ResolveIpv4Address(hostStr, controlPort, tcpAddr)) {
        setErr(2, LocText(@"无法解析主机地址", @"Unable to resolve host address"));
        return NO;
    }

    const int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) {
        setErr(3, LocText(@"创建 TCP Socket 失败", @"Failed to create TCP socket"));
        return NO;
    }

    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    const int effectiveTimeoutMs = (timeoutMs > 0) ? timeoutMs : 2500;
    timeval tv{};
    tv.tv_sec = effectiveTimeoutMs / 1000;
    tv.tv_usec = (effectiveTimeoutMs % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    int connectErr = 0;
    if (!ConnectTcpWithTimeout(fd, tcpAddr, effectiveTimeoutMs, connectErr)) {
        close(fd);
        NSString *hint = nil;
        if (connectErr == EHOSTUNREACH || connectErr == EPERM) {
            hint = LocText(@"（macOS 拦截了局域网访问：请在 系统设置 → 隐私与安全性 → 本地网络 中允许 nnStream）",
                           @"(Blocked by macOS Local Network privacy: allow nnStream in System Settings → Privacy & Security → Local Network)");
        } else if (connectErr == ETIMEDOUT) {
            hint = LocText(@"（连接超时：请确认主机在线且网络可达）",
                           @"(Connection timed out: verify the host is online and reachable)");
        } else {
            hint = LocText(@"（请确认 Windows 宿主已启动且端口已放行）",
                           @"(Make sure nnStream Host is running on Windows and TCP 48990 is allowed)");
        }
        NSString *fmt = LocText(@"连接 %@:%u 失败 [%d: %s] %@", @"Failed to connect to %@:%u [%d: %s] %@");
        setErr(4, [NSString stringWithFormat:fmt, host, controlPort, connectErr, strerror(connectErr), hint]);
        return NO;
    }

    // 1. Handshake: ClientHello -> ServerHello to check host capability and reachability.
    nn::proto::ClientHello hello{};
    hello.protocol_version = nn::proto::kProtocolVersion;
    hello.client_udp_port = nn::proto::kDefaultMediaPort;
    hello.capabilities = nn::proto::kCapPowerControl;
    std::snprintf(hello.client_name, sizeof(hello.client_name), "nnStream-macOS");

    nn::proto::ControlHeader helloHdr{};
    helloHdr.magic = nn::proto::kMagic;
    helloHdr.msg_type = static_cast<uint16_t>(nn::proto::ControlMsgType::ClientHello);
    helloHdr.payload_len = sizeof(hello);

    errno = 0;
    if (!SendAllFd(fd, &helloHdr, sizeof(helloHdr)) || !SendAllFd(fd, &hello, sizeof(hello))) {
        const int sendErr = errno;
        close(fd);
        NSString *fmt = LocText(@"发送握手请求失败 [%d: %s]", @"Failed to send handshake request [%d: %s]");
        setErr(5, [NSString stringWithFormat:fmt, sendErr, strerror(sendErr)]);
        return NO;
    }

    nn::proto::ControlHeader respHdr{};
    nn::proto::ServerHello srvHello{};
    errno = 0;
    const bool gotHdr = RecvAllFd(fd, &respHdr, sizeof(respHdr));
    const int hdrErr = errno;
    const bool validHdr = gotHdr &&
                          respHdr.magic == nn::proto::kMagic &&
                          respHdr.msg_type == static_cast<uint16_t>(nn::proto::ControlMsgType::ServerHello) &&
                          respHdr.payload_len == sizeof(srvHello);
    errno = 0;
    const bool gotBody = validHdr && RecvAllFd(fd, &srvHello, sizeof(srvHello));
    const int bodyErr = errno;
    if (!gotBody) {
        const int recvErr = !gotHdr ? hdrErr : (!validHdr ? 0 : bodyErr);
        close(fd);
        if (recvErr == EAGAIN || recvErr == EWOULDBLOCK || recvErr == ETIMEDOUT) {
            setErr(5, LocText(@"主机当前正忙（可能正在被其他设备串流）或未响应握手请求",
                              @"Host is currently busy (another stream may be active) or did not respond"));
        } else if (gotHdr && !validHdr) {
            setErr(5, LocText(@"握手失败：服务端协议版本不匹配", @"Handshake failed: host protocol version mismatch"));
        } else {
            setErr(5, LocText(@"握手失败：目标主机已关闭连接", @"Handshake failed: host closed connection"));
        }
        return NO;
    }

    if ((srvHello.capabilities & nn::proto::kCapPowerControl) == 0) {
        close(fd);
        setErr(6, isRestart
                      ? LocText(@"主机端版本过旧，不支持远程重启，请先更新 Windows 端 nnStream",
                                @"Host version does not support remote restart. Please update nnStream on Windows.")
                      : LocText(@"主机端版本过旧，不支持远程关机，请先更新 Windows 端 nnStream",
                                @"Host version does not support remote shutdown. Please update nnStream on Windows."));
        return NO;
    }

    // Allow up to 5s for the host to restore any warm virtual display topology before replying.
    timeval ackTv{};
    ackTv.tv_sec = 5;
    ackTv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &ackTv, sizeof(ackTv));

    nn::proto::PowerActionRequest req{};
    req.action = isRestart ? static_cast<uint8_t>(nn::proto::PowerActionType::Restart)
                           : static_cast<uint8_t>(nn::proto::PowerActionType::Shutdown);
    req.flags = force ? nn::proto::kPowerFlagForce : nn::proto::kPowerFlagNone;

    nn::proto::ControlHeader actHdr{};
    actHdr.magic = nn::proto::kMagic;
    actHdr.msg_type = static_cast<uint16_t>(nn::proto::ControlMsgType::PowerAction);
    actHdr.payload_len = sizeof(req);

    errno = 0;
    if (!SendAllFd(fd, &actHdr, sizeof(actHdr)) || !SendAllFd(fd, &req, sizeof(req))) {
        const int sendErr = errno;
        close(fd);
        NSString *fmt = isRestart
                            ? LocText(@"发送重启指令失败 [%d: %s]", @"Failed to send restart command [%d: %s]")
                            : LocText(@"发送关机指令失败 [%d: %s]", @"Failed to send shutdown command [%d: %s]");
        setErr(7, [NSString stringWithFormat:fmt, sendErr, strerror(sendErr)]);
        return NO;
    }

    nn::proto::ControlHeader ackHdr{};
    nn::proto::PowerActionResponse ackResp{};
    errno = 0;
    const bool gotAckHdr = RecvAllFd(fd, &ackHdr, sizeof(ackHdr));
    const int ackHdrErr = errno;
    const bool validAckHdr = gotAckHdr &&
                             ackHdr.magic == nn::proto::kMagic &&
                             ackHdr.msg_type == static_cast<uint16_t>(nn::proto::ControlMsgType::PowerActionAck) &&
                             ackHdr.payload_len == sizeof(ackResp);
    errno = 0;
    const bool gotAckBody = validAckHdr && RecvAllFd(fd, &ackResp, sizeof(ackResp));
    const int ackBodyErr = errno;
    close(fd);

    if (!gotAckBody) {
        const int recvErr = !gotAckHdr ? ackHdrErr : (!validAckHdr ? 0 : ackBodyErr);
        if (recvErr == EAGAIN || recvErr == EWOULDBLOCK || recvErr == ETIMEDOUT) {
            setErr(8, isRestart
                          ? LocText(@"等待主机重启确认超时", @"Timed out waiting for restart confirmation from host")
                          : LocText(@"等待主机关机确认超时", @"Timed out waiting for shutdown confirmation from host"));
        } else {
            setErr(8, isRestart
                          ? LocText(@"未收到主机重启确认回执", @"Did not receive restart acknowledgment from host")
                          : LocText(@"未收到主机关机确认回执", @"Did not receive shutdown acknowledgment from host"));
        }
        return NO;
    }

    if (ackResp.accepted == 0) {
        NSString *fmt = isRestart
                            ? LocText(@"Windows 拒绝执行重启（错误码 %u）",
                                      @"Windows failed to initiate restart (error %u)")
                            : LocText(@"Windows 拒绝执行关机（错误码 %u）",
                                      @"Windows failed to initiate shutdown (error %u)");
        setErr(9, [NSString stringWithFormat:fmt, ackResp.error_code]);
        return NO;
    }

    return YES;
}

+ (nullable NSString *)lookupArpMacForHost:(NSString *)host {
    const char *hostStr = [host UTF8String];
    sockaddr_in targetAddr{};
    if (!ResolveIpv4Address(hostStr, 0, targetAddr)) {
        return nil;
    }

    int mib[6] = {CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO};
    size_t needed = 0;
    std::vector<uint8_t> buf;

    for (int attempt = 0; attempt < 2; ++attempt) {
        if (sysctl(mib, 6, nullptr, &needed, nullptr, 0) < 0 || needed == 0) {
            return nil;
        }
        buf.resize(needed + (attempt == 0 ? 0 : 1024));
        size_t actual = buf.size();
        if (sysctl(mib, 6, buf.data(), &actual, nullptr, 0) == 0) {
            needed = actual;
            break;
        }
        if (errno != ENOMEM || attempt == 1) {
            return nil;
        }
    }

    const uint8_t *ptr = buf.data();
    const uint8_t *end = buf.data() + needed;
    while (ptr + sizeof(rt_msghdr) <= end) {
        const auto *rtm = reinterpret_cast<const rt_msghdr *>(ptr);
        if (rtm->rtm_msglen < sizeof(rt_msghdr) || ptr + rtm->rtm_msglen > end) {
            break;
        }
        const uint8_t *msgEnd = ptr + rtm->rtm_msglen;
        ptr += rtm->rtm_msglen;

        if ((rtm->rtm_addrs & (RTA_DST | RTA_GATEWAY)) != (RTA_DST | RTA_GATEWAY)) {
            continue;
        }

        const uint8_t *saPtr = reinterpret_cast<const uint8_t *>(rtm + 1);
        if (saPtr + sizeof(sockaddr_inarp) > msgEnd) {
            continue;
        }
        const auto *sin = reinterpret_cast<const sockaddr_inarp *>(saPtr);
        if (sin->sin_family != AF_INET ||
            sin->sin_len < sizeof(sockaddr_in) ||
            sin->sin_addr.s_addr != targetAddr.sin_addr.s_addr) {
            continue;
        }

        const size_t step = RouteRoundUp(sin->sin_len);
        const uint8_t *dlPtr = saPtr + step;
        if (dlPtr + offsetof(sockaddr_dl, sdl_data) > msgEnd) {
            continue;
        }
        const auto *sdl = reinterpret_cast<const sockaddr_dl *>(dlPtr);
        if (sdl->sdl_family != AF_LINK || sdl->sdl_alen != 6) {
            continue;
        }
        const size_t neededDlBytes = offsetof(sockaddr_dl, sdl_data) + sdl->sdl_nlen + sdl->sdl_alen;
        if (dlPtr + neededDlBytes > msgEnd) {
            continue;
        }

        const auto *mac = reinterpret_cast<const uint8_t *>(LLADDR(const_cast<sockaddr_dl *>(sdl)));
        if (!IsValidUnicastMac(mac)) {
            continue;
        }
        return [NSString stringWithFormat:@"%02X:%02X:%02X:%02X:%02X:%02X",
                                          mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]];
    }

    return nil;
}

+ (BOOL)sendWakeOnLanToMac:(NSString *)macAddress
                  hostHint:(nullable NSString *)hostHint
                     error:(NSError **)outError {
    uint8_t mac[6]{};
    if (!ParseMacBytes([macAddress UTF8String], mac)) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:10
                                        userInfo:@{NSLocalizedDescriptionKey:
                                            LocText(@"MAC 地址格式无效（示例：AA:BB:CC:DD:EE:FF）",
                                                    @"Invalid MAC address (e.g. AA:BB:CC:DD:EE:FF)")}];
        }
        return NO;
    }

    // Standard 102-byte Magic Packet: 6x 0xFF + 16x target MAC.
    uint8_t packet[102]{};
    std::memset(packet, 0xFF, 6);
    for (int i = 0; i < 16; ++i) {
        std::memcpy(packet + 6 + i * 6, mac, 6);
    }

    bool hasTargetIp = false;
    uint32_t targetIp = 0;
    if (hostHint != nil && hostHint.length > 0) {
        sockaddr_in hintAddr{};
        if (ResolveIpv4Address([hostHint UTF8String], 0, hintAddr)) {
            hasTargetIp = true;
            targetIp = hintAddr.sin_addr.s_addr;
        }
    }

    struct LanInterface {
        unsigned int ifIndex;
        uint32_t ip;
        uint32_t mask;
        uint32_t directedBcast;
    };

    std::vector<LanInterface> allInterfaces;
    ifaddrs *ifList = nullptr;
    if (getifaddrs(&ifList) == 0 && ifList != nullptr) {
        for (ifaddrs *ifa = ifList; ifa != nullptr; ifa = ifa->ifa_next) {
            if (!ifa->ifa_name || !ifa->ifa_addr || !ifa->ifa_netmask) continue;
            if (ifa->ifa_addr->sa_family != AF_INET) continue;
            if ((ifa->ifa_flags & IFF_UP) == 0) continue;
            if ((ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
            if ((ifa->ifa_flags & IFF_BROADCAST) == 0) continue;
            if ((ifa->ifa_flags & IFF_POINTOPOINT) != 0) continue;

            const unsigned int ifIndex = if_nametoindex(ifa->ifa_name);
            if (ifIndex == 0) continue;

            const uint32_t ip = reinterpret_cast<const sockaddr_in *>(ifa->ifa_addr)->sin_addr.s_addr;
            const uint32_t mask = reinterpret_cast<const sockaddr_in *>(ifa->ifa_netmask)->sin_addr.s_addr;
            if (ip == 0) continue;

            const uint32_t directedBcast = (ip & mask) | ~mask;
            allInterfaces.push_back(LanInterface{ifIndex, ip, mask, directedBcast});
        }
        freeifaddrs(ifList);
    }

    if (allInterfaces.empty()) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:11
                                        userInfo:@{NSLocalizedDescriptionKey:
                                            LocText(@"未找到可用的局域网物理网卡",
                                                    @"No active LAN network interface found")}];
        }
        return NO;
    }

    std::vector<LanInterface> selectedInterfaces;
    if (hasTargetIp) {
        for (const auto &iface : allInterfaces) {
            if ((iface.ip & iface.mask) == (targetIp & iface.mask)) {
                selectedInterfaces.push_back(iface);
            }
        }
    }
    if (selectedInterfaces.empty()) {
        selectedInterfaces = allInterfaces;
    }

    struct SendTarget {
        unsigned int ifIndex;
        uint32_t bcastAddr;
    };
    std::vector<SendTarget> targets;
    auto addTarget = [&targets](unsigned int ifIndex, uint32_t addr) {
        for (const auto &t : targets) {
            if (t.ifIndex == ifIndex && t.bcastAddr == addr) return;
        }
        targets.push_back(SendTarget{ifIndex, addr});
    };
    for (const auto &iface : selectedInterfaces) {
        addTarget(iface.ifIndex, iface.directedBcast);
        if (iface.directedBcast != htonl(INADDR_BROADCAST)) {
            addTarget(iface.ifIndex, htonl(INADDR_BROADCAST));
        }
    }

    int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) {
        const int err = errno;
        if (outError) {
            NSString *fmt = LocText(@"创建唤醒套接字失败 [%d: %s]", @"Failed to create wake socket [%d: %s]");
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:12
                                        userInfo:@{NSLocalizedDescriptionKey:
                                            [NSString stringWithFormat:fmt, err, strerror(err)]}];
        }
        return NO;
    }

    int broadcastEnable = 1;
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, sizeof(broadcastEnable));

    int sentCount = 0;
    int firstErr = 0;
    for (int burst = 0; burst < 3; ++burst) {
        if (burst > 0) {
            usleep(80000);
        }
        for (const auto &target : targets) {
            unsigned int idx = target.ifIndex;
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof(idx));

            sockaddr_in dst{};
            dst.sin_family = AF_INET;
            dst.sin_port = htons(9);
            dst.sin_addr.s_addr = target.bcastAddr;

            ssize_t n = sendto(fd, packet, sizeof(packet), 0, reinterpret_cast<const sockaddr *>(&dst), sizeof(dst));
            if (n == static_cast<ssize_t>(sizeof(packet))) {
                ++sentCount;
            } else if (firstErr == 0) {
                firstErr = errno;
            }
        }
    }
    close(fd);

    if (sentCount == 0) {
        if (outError) {
            NSString *msg = nil;
            if (firstErr == EPERM || firstErr == EACCES || firstErr == EHOSTUNREACH) {
                msg = LocText(@"发送唤醒包被系统阻止，请检查 macOS「系统设置 → 隐私与安全性 → 本地网络」权限",
                              @"Wake packet blocked; check macOS System Settings -> Privacy & Security -> Local Network");
            } else {
                NSString *fmt = LocText(@"发送唤醒包失败 [%d: %s]", @"Failed to send wake packet [%d: %s]");
                msg = [NSString stringWithFormat:fmt, firstErr, strerror(firstErr)];
            }
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:13
                                        userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }

    return YES;
}

+ (NNRouteInterfaceKind)routeKindForHost:(NSString *)host {
    const char *hostStr = [host UTF8String];
    sockaddr_in udpAddr{};
    if (!ResolveIpv4Address(hostStr, 48991, udpAddr)) {
        return NNRouteInterfaceKindUnknown;
    }

    int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) {
        return NNRouteInterfaceKindUnknown;
    }
    NNRouteInterfaceKind kind = NNRouteInterfaceKindUnknown;
    if (connect(fd, reinterpret_cast<const sockaddr *>(&udpAddr), sizeof(udpAddr)) == 0) {
        kind = QueryRouteKindForConnectedSocket(fd);
    }
    close(fd);
    return kind;
}

+ (NNHostProbeStatus)probeHost:(NSString *)host
                     mediaPort:(uint16_t)mediaPort
                     timeoutMs:(int)timeoutMs {
    return [self probeHostDetails:host mediaPort:mediaPort timeoutMs:timeoutMs].status;
}

+ (NNHostProbeResultC)probeHostDetails:(NSString *)host
                             mediaPort:(uint16_t)mediaPort
                             timeoutMs:(int)timeoutMs {
    NNHostProbeResultC result{};
    result.status = NNHostProbeStatusUnreachable;
    result.routeKind = NNRouteInterfaceKindUnknown;
    result.rttMs = -1.0;
    result.resolvedIpv4HostOrder = 0;

    const char *hostStr = [host UTF8String];
    sockaddr_in udpAddr{};
    if (!ResolveIpv4Address(hostStr, mediaPort, udpAddr)) {
        return result;
    }
    result.resolvedIpv4HostOrder = ntohl(udpAddr.sin_addr.s_addr);

    int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) {
        return result;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    if (connect(fd, reinterpret_cast<const sockaddr *>(&udpAddr), sizeof(udpAddr)) < 0) {
        close(fd);
        return result;
    }
    result.routeKind = QueryRouteKindForConnectedSocket(fd);

    auto sendProbePing = [fd](uint32_t seq, int &outErr) -> bool {
        uint8_t pkt[sizeof(nn::proto::UdpHeader) + sizeof(nn::proto::PingPacket)]{};
        nn::proto::UdpHeader uh{};
        uh.magic = nn::proto::kMagic;
        uh.packet_type = static_cast<uint8_t>(nn::proto::UdpPacketType::Ping);
        uh.flags = nn::proto::kUdpFlagProbeOnly;
        uh.payload_len = sizeof(nn::proto::PingPacket);

        nn::proto::PingPacket pp{};
        pp.seq = seq;
        pp.client_send_ts_us = NowMicros();

        std::memcpy(pkt, &uh, sizeof(uh));
        std::memcpy(pkt + sizeof(uh), &pp, sizeof(pp));

        const ssize_t sent = send(fd, pkt, sizeof(pkt), 0);
        if (sent == static_cast<ssize_t>(sizeof(pkt))) {
            outErr = 0;
            return true;
        }
        outErr = errno;
        return false;
    };

    auto waitForPong = [fd](uint32_t seqA, uint32_t seqB, int waitMs, double &outRttMs) -> NNHostProbeStatus {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(waitMs);
        while (true) {
            const auto now = std::chrono::steady_clock::now();
            if (now >= deadline) {
                return NNHostProbeStatusUnreachable;
            }
            const int remainMs = std::max(1, static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count()));

            pollfd pfd{};
            pfd.fd = fd;
            pfd.events = POLLIN;
            const int prc = poll(&pfd, 1, remainMs);
            if (prc < 0) {
                if (errno == EINTR) continue;
                return NNHostProbeStatusUnreachable;
            }
            if (prc == 0) {
                return NNHostProbeStatusUnreachable;
            }

            if (pfd.revents & POLLERR) {
                int soErr = 0;
                socklen_t soLen = sizeof(soErr);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == ECONNREFUSED) {
                    return NNHostProbeStatusNetworkAlivePortClosed;
                }
            }

            uint8_t buf[256]{};
            const ssize_t n = recv(fd, buf, sizeof(buf), MSG_DONTWAIT);
            if (n < 0) {
                if (errno == ECONNREFUSED) {
                    return NNHostProbeStatusNetworkAlivePortClosed;
                }
                if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    continue;
                }
                return NNHostProbeStatusUnreachable;
            }

            if (n == static_cast<ssize_t>(sizeof(nn::proto::UdpHeader) + sizeof(nn::proto::PingPacket))) {
                nn::proto::UdpHeader rh{};
                nn::proto::PingPacket rpp{};
                std::memcpy(&rh, buf, sizeof(rh));
                std::memcpy(&rpp, buf + sizeof(rh), sizeof(rpp));
                if (rh.magic == nn::proto::kMagic &&
                    rh.packet_type == static_cast<uint8_t>(nn::proto::UdpPacketType::Pong) &&
                    (rpp.seq == seqA || rpp.seq == seqB)) {
                    const uint64_t nowUs = NowMicros();
                    if (nowUs >= rpp.client_send_ts_us) {
                        const double rtt = static_cast<double>(nowUs - rpp.client_send_ts_us) / 1000.0;
                        if (rtt >= 0.0 && rtt < 10000.0) {
                            outRttMs = rtt;
                        }
                    }
                    return NNHostProbeStatusServiceReady;
                }
            }
        }
    };

    const int totalTimeoutMs = timeoutMs > 0 ? timeoutMs : 800;
    const int firstWaitMs = std::min(350, std::max(150, totalTimeoutMs / 2));
    const int secondWaitMs = totalTimeoutMs - firstWaitMs;

    const uint32_t seq1 = gProbeSeq.fetch_add(1);
    int sendErr = 0;
    if (!sendProbePing(seq1, sendErr)) {
        close(fd);
        result.status = (sendErr == ECONNREFUSED) ? NNHostProbeStatusNetworkAlivePortClosed : NNHostProbeStatusUnreachable;
        return result;
    }

    double rttMs = -1.0;
    NNHostProbeStatus status = waitForPong(seq1, seq1, firstWaitMs, rttMs);
    if (status == NNHostProbeStatusUnreachable && secondWaitMs > 0) {
        const uint32_t seq2 = gProbeSeq.fetch_add(1);
        if (!sendProbePing(seq2, sendErr)) {
            close(fd);
            result.status = (sendErr == ECONNREFUSED) ? NNHostProbeStatusNetworkAlivePortClosed : NNHostProbeStatusUnreachable;
            return result;
        }
        status = waitForPong(seq1, seq2, secondWaitMs, rttMs);
    }

    close(fd);
    result.status = status;
    result.rttMs = (status == NNHostProbeStatusServiceReady) ? rttMs : -1.0;
    return result;
}

- (void)sendMouseAbsX:(uint16_t)normX y:(uint16_t)normY {
    nn::proto::MouseMoveAbsPacket p{};
    p.seq = _inputSeq++;
    p.norm_x = normX;
    p.norm_y = normY;
    [self sendUdpPacketType:nn::proto::UdpPacketType::MouseMoveAbs payload:&p length:sizeof(p)];
}

- (void)sendMouseRelDx:(int16_t)dx dy:(int16_t)dy {
    nn::proto::MouseMoveRelPacket p{};
    p.seq = _inputSeq++;
    p.dx = dx;
    p.dy = dy;
    [self sendUdpPacketType:nn::proto::UdpPacketType::MouseMoveRel payload:&p length:sizeof(p)];
}

- (void)sendMouseButton:(uint8_t)button pressed:(BOOL)pressed {
    nn::proto::MouseButtonPacket p{};
    p.seq = _inputSeq++;
    p.button = button;
    p.pressed = pressed ? 1 : 0;
    [self sendUdpPacketType:nn::proto::UdpPacketType::MouseButton payload:&p length:sizeof(p)];
}

- (void)sendMouseWheelDx:(int16_t)dx dy:(int16_t)dy {
    nn::proto::MouseWheelPacket p{};
    p.seq = _inputSeq++;
    p.delta_x = dx;
    p.delta_y = dy;
    [self sendUdpPacketType:nn::proto::UdpPacketType::MouseWheel payload:&p length:sizeof(p)];
}

- (void)sendKeyScancode:(uint16_t)scancode vkCode:(uint16_t)vkCode pressed:(BOOL)pressed extended:(BOOL)extended {
    nn::proto::KeyEventPacket p{};
    p.seq = _inputSeq++;
    p.scancode = scancode;
    p.vk_code = vkCode;
    p.pressed = pressed ? 1 : 0;
    p.extended = extended ? 1 : 0;
    [self sendUdpPacketType:nn::proto::UdpPacketType::KeyEvent payload:&p length:sizeof(p)];
}

- (void)sendGamepadIndex:(uint8_t)index
                 buttons:(uint16_t)buttons
             leftTrigger:(uint8_t)lt
            rightTrigger:(uint8_t)rt
                 thumbLX:(int16_t)lx
                 thumbLY:(int16_t)ly
                 thumbRX:(int16_t)rx
                 thumbRY:(int16_t)ry {
    nn::proto::GamepadStatePacket p{};
    p.seq = _inputSeq++;
    p.controller_index = index;
    p.buttons = buttons;
    p.left_trigger = lt;
    p.right_trigger = rt;
    p.thumb_lx = lx;
    p.thumb_ly = ly;
    p.thumb_rx = rx;
    p.thumb_ry = ry;
    [self sendUdpPacketType:nn::proto::UdpPacketType::GamepadState payload:&p length:sizeof(p)];
}

- (void)recordDecodedFrameBytes:(NSUInteger)bytes decodeMs:(double)decodeMs hostEncodeMs:(double)hostEncodeMs {
    std::lock_guard<std::mutex> lock(_statsMutex);
    _stats.RecordFrame(NowMicros(), static_cast<size_t>(bytes), decodeMs, hostEncodeMs);
}

- (NNStreamStatsC)statsSnapshot {
    std::lock_guard<std::mutex> lock(_statsMutex);
    const auto s = _stats.Snapshot(NowMicros());
    NNStreamStatsC out{};
    out.fps = s.fps;
    out.bitrateMbps = s.bitrate_mbps;
    out.rxBitrateMbps = s.rx_bitrate_mbps;
    out.avgFrameIntervalMs = s.avg_frame_interval_ms;
    out.p95FrameIntervalMs = s.p95_frame_interval_ms;
    out.rttMs = s.rtt_ms;
    out.hostEncodeMs = s.host_encode_ms;
    out.decodeMs = s.decode_ms;
    out.fecRecoveredStripes = s.fec_recovered_stripes;
    out.droppedFrames = s.dropped_frames;
    out.packetLossPercent = s.packet_loss_percent;
    return out;
}

@end
