#import "NNStreamBridge.h"

#include "nnstream/protocol.hpp"
#include "nnstream/stats.hpp"
#include "nnstream/video_packetizer.hpp"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <mutex>
#include <thread>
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

nn::proto::StreamConfig ToProtoConfig(const NNStreamConfigC &c) {
    nn::proto::StreamConfig cfg{};
    cfg.width = c.width;
    cfg.height = c.height;
    cfg.fps = c.fps;
    cfg.fec_percent = c.fecPercent;
    cfg.bitrate_kbps = c.bitrateKbps;
    cfg.codec = static_cast<uint8_t>(c.hdrEnabled ? nn::proto::CodecType::Hevc10BitHdr
                                                  : nn::proto::CodecType::Hevc8Bit);
    cfg.intra_refresh_frames = 30;
    cfg.flags = 0;
    if (c.hdrEnabled) cfg.flags |= nn::proto::kConfigHdrEnabled;
    if (c.useVirtualDisplay) {
        cfg.flags |= nn::proto::kConfigUseVirtualDisplay | nn::proto::kConfigExclusiveVirtualDisplay;
    }
    if (c.keepVirtualDisplayOnDisconnect) cfg.flags |= nn::proto::kConfigKeepVirtualDisplayOnDisconnect;
    if (c.localCursorEnabled) cfg.flags |= nn::proto::kConfigLocalCursorEnabled;
    if (c.audioEnabled) cfg.flags |= nn::proto::kConfigAudioEnabled;
    if (c.gamepadEnabled) cfg.flags |= nn::proto::kConfigGamepadEnabled;
    return cfg;
}

} // namespace

@implementation NNStreamClientCore {
    std::atomic<bool> _running;
    std::atomic<bool> _connected;
    int _tcpFd;
    int _udpFd;
    sockaddr_in _serverUdpAddr;

    std::mutex _tcpSendMutex;
    std::mutex _statsMutex;
    std::atomic<uint32_t> _inputSeq;
    std::atomic<uint32_t> _pingSeq;
    std::atomic<uint64_t> _lastIdrFeedbackUs;

    nn::net::VideoDepacketizer _depacketizer;
    nn::stats::RollingStats _stats;

    std::thread _tcpRecvThread;
    std::thread _udpRecvThread;
    std::thread _pingThread;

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
        _serverGpuName = @"";
        _serverCapabilities = {false, false};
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
    std::lock_guard<std::mutex> lock(_tcpSendMutex);
    if (_tcpFd < 0) return NO;

    nn::proto::ControlHeader hdr{};
    hdr.magic = nn::proto::kMagic;
    hdr.msg_type = static_cast<uint16_t>(type);
    hdr.flags = flags;
    hdr.payload_len = len;
    if (!SendAllFd(_tcpFd, &hdr, sizeof(hdr))) {
        return NO;
    }
    if (len > 0 && payload != nullptr) {
        return SendAllFd(_tcpFd, payload, len) ? YES : NO;
    }
    return YES;
}

- (void)sendUdpPacketType:(nn::proto::UdpPacketType)type payload:(const void *)payload length:(uint16_t)len {
    if (!_running.load() || _udpFd < 0) return;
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
    sendto(_udpFd,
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
    _tcpFd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (_tcpFd < 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"nnStream"
                                            code:3
                                        userInfo:@{NSLocalizedDescriptionKey: LocText(@"创建 TCP Socket 失败", @"Failed to create TCP socket")}];
        }
        return NO;
    }
    int one = 1;
    setsockopt(_tcpFd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(_tcpFd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    int connectErr = 0;
    if (!ConnectTcpWithTimeout(_tcpFd, tcpAddr, 4000, connectErr)) {
        close(_tcpFd);
        _tcpFd = -1;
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
    setsockopt(_tcpFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(_tcpFd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    // 2. Open local UDP socket with 8MB receive buffer for 200Mbps 4K bursts.
    _udpFd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (_udpFd < 0) {
        close(_tcpFd);
        _tcpFd = -1;
        return NO;
    }
    int bufSize = 8 * 1024 * 1024;
    setsockopt(_udpFd, SOL_SOCKET, SO_RCVBUF, &bufSize, sizeof(bufSize));
    setsockopt(_udpFd, SOL_SOCKET, SO_SNDBUF, &bufSize, sizeof(bufSize));

    sockaddr_in localUdp{};
    localUdp.sin_family = AF_INET;
    localUdp.sin_addr.s_addr = INADDR_ANY;
    localUdp.sin_port = 0; // Ephemeral local UDP port
    bind(_udpFd, reinterpret_cast<sockaddr *>(&localUdp), sizeof(localUdp));

    socklen_t localLen = sizeof(localUdp);
    getsockname(_udpFd, reinterpret_cast<sockaddr *>(&localUdp), &localLen);
    const uint16_t localUdpPort = ntohs(localUdp.sin_port);

    _serverUdpAddr = tcpAddr;
    _serverUdpAddr.sin_port = htons(mediaPort);

    // 3. Handshake: ClientHello -> ServerHello (guarded by 4s socket timeout).
    nn::proto::ClientHello hello{};
    hello.protocol_version = nn::proto::kProtocolVersion;
    hello.client_udp_port = localUdpPort;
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
    const bool gotHdr = RecvAllFd(_tcpFd, &respHdr, sizeof(respHdr));
    const int hdrErr = errno;
    const bool validHdr = gotHdr &&
                          respHdr.magic == nn::proto::kMagic &&
                          respHdr.msg_type == static_cast<uint16_t>(nn::proto::ControlMsgType::ServerHello) &&
                          respHdr.payload_len == sizeof(srvHello);
    errno = 0;
    const bool gotBody = validHdr && RecvAllFd(_tcpFd, &srvHello, sizeof(srvHello));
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
    setsockopt(_tcpFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    _serverUdpAddr.sin_port = htons(srvHello.server_udp_port);
    _serverGpuName = [NSString stringWithUTF8String:srvHello.gpu_name] ?: @"Hardware GPU";
    _serverCapabilities.hasVirtualDisplayDriver = srvHello.has_virtual_display_driver != 0;
    _serverCapabilities.hasVigemDriver = srvHello.has_vigem_driver != 0;

    _depacketizer.Reset();
    {
        std::lock_guard<std::mutex> lock(_statsMutex);
        _stats.Reset();
    }
    _lastIdrFeedbackUs = 0;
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

        std::vector<uint8_t> buf(2048);
        while (strong->_running.load()) {
            ssize_t n = recv(strong->_udpFd, buf.data(), buf.size(), 0);
            if (n < static_cast<ssize_t>(sizeof(nn::proto::UdpHeader))) {
                if (!strong->_running.load()) break;
                continue;
            }
            nn::proto::UdpHeader uh{};
            std::memcpy(&uh, buf.data(), sizeof(uh));
            if (uh.magic != nn::proto::kMagic) continue;

            const auto ptype = static_cast<nn::proto::UdpPacketType>(uh.packet_type);
            if (ptype == nn::proto::UdpPacketType::VideoShard) {
                auto res = strong->_depacketizer.PushDatagram(buf.data(), static_cast<size_t>(n));
                if (res.expected_data_shards > 0 || res.lost_data_shards > 0 ||
                    res.fec_recovered_stripes > 0 || res.dropped_frames > 0) {
                    std::lock_guard<std::mutex> lock(strong->_statsMutex);
                    strong->_stats.RecordPacketStats(NowMicros(),
                                                     res.expected_data_shards,
                                                     res.lost_data_shards,
                                                     res.fec_recovered_stripes,
                                                     res.dropped_frames);
                }
                if (res.request_idr) {
                    const uint64_t nowUs = NowMicros();
                    uint64_t prevUs = strong->_lastIdrFeedbackUs.load();
                    if (nowUs >= prevUs + 200000ULL &&
                        strong->_lastIdrFeedbackUs.compare_exchange_strong(prevUs, nowUs)) {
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
                    handler(pcm, ah.sample_rate, ah.channels, ah.format);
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

        while (strong->_running.load()) {
            nn::proto::ControlHeader hdr{};
            if (!RecvAllFd(strong->_tcpFd, &hdr, sizeof(hdr))) {
                break;
            }
            if (hdr.magic != nn::proto::kMagic || hdr.payload_len > 4 * 1024 * 1024) {
                break;
            }
            std::vector<uint8_t> payload(hdr.payload_len);
            if (hdr.payload_len > 0 && !RecvAllFd(strong->_tcpFd, payload.data(), payload.size())) {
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
    nn::proto::StreamConfig protoCfg = ToProtoConfig(config);
    [self sendControlType:nn::proto::ControlMsgType::StartStream payload:&protoCfg length:sizeof(protoCfg)];
    return YES;
}

- (void)updateConfig:(NNStreamConfigC)config {
    if (!_connected.load()) return;
    nn::proto::StreamConfig protoCfg = ToProtoConfig(config);
    [self sendControlType:nn::proto::ControlMsgType::UpdateConfig payload:&protoCfg length:sizeof(protoCfg)];
}

- (void)requestIdr {
    if (!_connected.load()) return;
    [self sendControlType:nn::proto::ControlMsgType::RequestIdr payload:nullptr length:0];
}

- (void)disconnect {
    [self disconnectWithForceRestoreDisplay:NO];
}

- (void)disconnectWithForceRestoreDisplay:(BOOL)forceRestoreDisplay {
    if (_connected.exchange(false)) {
        const uint16_t flags = forceRestoreDisplay
                                   ? nn::proto::kControlFlagForceRestoreDisplay
                                   : nn::proto::kControlFlagNone;
        [self sendControlType:nn::proto::ControlMsgType::StopStream flags:flags payload:nullptr length:0];
        if (_tcpFd >= 0) {
            shutdown(_tcpFd, SHUT_WR);
            // Allow the 12-byte StopStream header + FIN to flush before closing the socket.
            std::this_thread::sleep_for(std::chrono::milliseconds(30));
        }
    }
    _running = false;

    if (_tcpFd >= 0) {
        shutdown(_tcpFd, SHUT_RDWR);
        close(_tcpFd);
        _tcpFd = -1;
    }
    if (_udpFd >= 0) {
        shutdown(_udpFd, SHUT_RDWR);
        close(_udpFd);
        _udpFd = -1;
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
