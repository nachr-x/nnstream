#include "net_server.hpp"
#include "host_ipc.hpp"

#include <algorithm>
#include <chrono>
#include <cstring>
#include <iostream>

#include <avrt.h>
#include <iphlpapi.h>
#include <mstcpip.h>
#include <netioapi.h>

namespace nn::win {

namespace {

uint64_t NowMicros() {
    using namespace std::chrono;
    return static_cast<uint64_t>(duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count());
}

} // namespace

NetServer::NetServer() {
    WSADATA wsa{};
    WSAStartup(MAKEWORD(2, 2), &wsa);
}

NetServer::~NetServer() {
    Stop();
    WSACleanup();
}

bool NetServer::Start(uint16_t control_port,
                      uint16_t media_port,
                      const nn::proto::ServerHello& server_hello,
                      ServerCallbacks callbacks,
                      std::string& out_error) {
    Stop();
    server_hello_ = server_hello;
    server_capabilities_ = server_hello.capabilities;
    callbacks_ = std::move(callbacks);

    // 1. Create TCP control listener (TCP_NODELAY enabled).
    tcp_listen_sock_ = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (tcp_listen_sock_ == INVALID_SOCKET) {
        out_error = "Failed to create TCP socket";
        return false;
    }
    int reuse = 1;
    setsockopt(tcp_listen_sock_, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&reuse), sizeof(reuse));

    sockaddr_in tcp_addr{};
    tcp_addr.sin_family = AF_INET;
    tcp_addr.sin_addr.s_addr = INADDR_ANY;
    tcp_addr.sin_port = htons(control_port);
    if (bind(tcp_listen_sock_, reinterpret_cast<sockaddr*>(&tcp_addr), sizeof(tcp_addr)) == SOCKET_ERROR ||
        listen(tcp_listen_sock_, 2) == SOCKET_ERROR) {
        out_error = "Failed to bind/listen TCP control port";
        return false;
    }

    // 2. Create high-throughput UDP socket (8MB buffers for 200Mbps 4K bursts).
    udp_sock_ = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (udp_sock_ == INVALID_SOCKET) {
        out_error = "Failed to create UDP socket";
        return false;
    }
    int buf_size = 8 * 1024 * 1024;
    setsockopt(udp_sock_, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<const char*>(&buf_size), sizeof(buf_size));
    setsockopt(udp_sock_, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&buf_size), sizeof(buf_size));

    sockaddr_in udp_addr{};
    udp_addr.sin_family = AF_INET;
    udp_addr.sin_addr.s_addr = INADDR_ANY;
    udp_addr.sin_port = htons(media_port);
    if (bind(udp_sock_, reinterpret_cast<sockaddr*>(&udp_addr), sizeof(udp_addr)) == SOCKET_ERROR) {
        out_error = "Failed to bind UDP media port";
        return false;
    }

    running_ = true;
    tcp_send_thread_ = std::thread(&NetServer::TcpSendLoop, this);
    tcp_thread_ = std::thread(&NetServer::TcpAcceptLoop, this);
    udp_thread_ = std::thread(&NetServer::UdpRecvLoop, this);
    return true;
}

void NetServer::UpdateServerCapabilities(uint32_t capabilities) {
    server_capabilities_.store(capabilities);
}

void NetServer::Stop() {
    {
        std::lock_guard<std::mutex> lock(tcp_send_mutex_);
        running_ = false;
        priority_send_queue_.clear();
        has_pending_clipboard_ = false;
        pending_clipboard_.clear();
    }
    client_connected_ = false;
    client_capabilities_ = 0;

    const SOCKET active_client = tcp_client_sock_.load();
    if (active_client != INVALID_SOCKET) {
        shutdown(active_client, SD_BOTH);
    }
    if (tcp_listen_sock_ != INVALID_SOCKET) {
        closesocket(tcp_listen_sock_);
        tcp_listen_sock_ = INVALID_SOCKET;
    }
    if (udp_sock_ != INVALID_SOCKET) {
        closesocket(udp_sock_);
        udp_sock_ = INVALID_SOCKET;
    }

    tcp_send_cv_.notify_all();
    if (tcp_send_thread_.joinable()) tcp_send_thread_.join();
    if (tcp_thread_.joinable()) tcp_thread_.join();
    if (udp_thread_.joinable()) udp_thread_.join();

    const SOCKET leftover = tcp_client_sock_.exchange(INVALID_SOCKET);
    if (leftover != INVALID_SOCKET) {
        closesocket(leftover);
    }
}

bool NetServer::RecvAll(SOCKET sock, void* buf, size_t len) {
    auto* p = static_cast<char*>(buf);
    size_t got = 0;
    while (got < len) {
        int r = recv(sock, p + got, static_cast<int>(len - got), 0);
        if (r <= 0) return false;
        got += static_cast<size_t>(r);
    }
    return true;
}

bool NetServer::SendAll(SOCKET sock, const void* buf, size_t len) {
    const auto* p = static_cast<const char*>(buf);
    size_t sent = 0;
    while (sent < len) {
        int s = send(sock, p + sent, static_cast<int>(len - sent), 0);
        if (s <= 0) return false;
        sent += static_cast<size_t>(s);
    }
    return true;
}

bool NetServer::SendControlMessage(nn::proto::ControlMsgType type, const void* payload, uint32_t payload_len) {
    {
        std::lock_guard<std::mutex> lock(tcp_send_mutex_);
        if (!running_.load() || tcp_client_sock_.load() == INVALID_SOCKET) {
            return false;
        }

        if (type == nn::proto::ControlMsgType::ClipboardText) {
            if (payload_len == 0 || !payload) {
                return false;
            }
            pending_clipboard_.assign(static_cast<const char*>(payload), payload_len);
            has_pending_clipboard_ = true;
        } else {
            if (type == nn::proto::ControlMsgType::CursorShapeUpdate ||
                type == nn::proto::ControlMsgType::CursorPositionSync) {
                priority_send_queue_.erase(
                    std::remove_if(priority_send_queue_.begin(),
                                   priority_send_queue_.end(),
                                   [type](const QueuedControlMsg& msg) {
                                       return msg.type == type;
                                   }),
                    priority_send_queue_.end());
            }

            if (priority_send_queue_.size() >= 64) {
                auto drop_it = std::find_if(priority_send_queue_.begin(),
                                            priority_send_queue_.end(),
                                            [](const QueuedControlMsg& msg) {
                                                return msg.type != nn::proto::ControlMsgType::ServerHello;
                                            });
                if (drop_it != priority_send_queue_.end()) {
                    priority_send_queue_.erase(drop_it);
                } else {
                    priority_send_queue_.pop_front();
                }
            }

            QueuedControlMsg msg{};
            msg.type = type;
            if (payload_len > 0 && payload) {
                const auto* bytes = static_cast<const uint8_t*>(payload);
                msg.payload.assign(bytes, bytes + payload_len);
            }
            priority_send_queue_.push_back(std::move(msg));
        }
    }
    tcp_send_cv_.notify_one();
    return true;
}

void NetServer::TcpSendLoop() {
    while (true) {
        SOCKET sock = INVALID_SOCKET;
        uint64_t gen = 0;
        nn::proto::ControlMsgType type{};
        std::vector<uint8_t> vec_payload;
        std::string str_payload;
        bool use_str = false;

        {
            std::unique_lock<std::mutex> lock(tcp_send_mutex_);
            tcp_send_cv_.wait(lock, [&]() {
                return !running_.load() ||
                       (tcp_client_sock_.load() != INVALID_SOCKET &&
                        (!priority_send_queue_.empty() || has_pending_clipboard_));
            });
            if (!running_.load()) {
                break;
            }
            sock = tcp_client_sock_.load();
            if (sock == INVALID_SOCKET) {
                continue;
            }
            gen = tcp_session_gen_;
            if (!priority_send_queue_.empty()) {
                QueuedControlMsg msg = std::move(priority_send_queue_.front());
                priority_send_queue_.pop_front();
                type = msg.type;
                vec_payload = std::move(msg.payload);
            } else if (has_pending_clipboard_) {
                type = nn::proto::ControlMsgType::ClipboardText;
                str_payload = std::move(pending_clipboard_);
                pending_clipboard_.clear();
                has_pending_clipboard_ = false;
                use_str = true;
            } else {
                continue;
            }
            tcp_sending_ = true;
        }

        const void* data_ptr = use_str ? static_cast<const void*>(str_payload.data())
                                       : static_cast<const void*>(vec_payload.data());
        const uint32_t data_len = static_cast<uint32_t>(use_str ? str_payload.size() : vec_payload.size());

        nn::proto::ControlHeader hdr{};
        hdr.magic = nn::proto::kMagic;
        hdr.msg_type = static_cast<uint16_t>(type);
        hdr.payload_len = data_len;

        bool ok = SendAll(sock, &hdr, sizeof(hdr));
        if (ok && data_len > 0 && data_ptr) {
            ok = SendAll(sock, data_ptr, data_len);
        }

        {
            std::lock_guard<std::mutex> lock(tcp_send_mutex_);
            tcp_sending_ = false;
            if (!ok && gen == tcp_session_gen_ && tcp_client_sock_.load() == sock) {
                shutdown(sock, SD_BOTH);
            }
        }
        tcp_send_done_cv_.notify_all();
    }
}

bool NetServer::SendCursorShape(const nn::proto::CursorShapeHeader& hdr,
                                const std::vector<uint8_t>& bgra_pixels) {
    std::vector<uint8_t> buf(sizeof(hdr) + bgra_pixels.size());
    std::memcpy(buf.data(), &hdr, sizeof(hdr));
    if (!bgra_pixels.empty()) {
        std::memcpy(buf.data() + sizeof(hdr), bgra_pixels.data(), bgra_pixels.size());
    }
    return SendControlMessage(nn::proto::ControlMsgType::CursorShapeUpdate,
                              buf.data(),
                              static_cast<uint32_t>(buf.size()));
}

bool NetServer::SendCursorPosition(const nn::proto::CursorPositionSync& pos) {
    return SendControlMessage(nn::proto::ControlMsgType::CursorPositionSync, &pos, sizeof(pos));
}

bool NetServer::SendGamepadRumble(const nn::proto::GamepadRumble& rumble) {
    return SendControlMessage(nn::proto::ControlMsgType::GamepadRumble, &rumble, sizeof(rumble));
}

bool NetServer::SendDisplayColorInfo(const nn::proto::DisplayColorInfo& info) {
    return SendControlMessage(nn::proto::ControlMsgType::DisplayColorInfo, &info, sizeof(info));
}

bool NetServer::SendClipboardText(const std::string& utf8_text) {
    if (!ClientSupportsClipboardText() || utf8_text.empty() ||
        utf8_text.size() > nn::proto::kMaxClipboardTextBytes) {
        return false;
    }
    return SendControlMessage(nn::proto::ControlMsgType::ClipboardText,
                              utf8_text.data(),
                              static_cast<uint32_t>(utf8_text.size()));
}

bool NetServer::SendUdpToClient(const uint8_t* data, size_t len) {
    sockaddr_in dst{};
    {
        std::lock_guard<std::mutex> lock(client_udp_mutex_);
        if (!has_client_udp_addr_) return false;
        dst = client_udp_addr_;
    }
    int sent = sendto(udp_sock_,
                      reinterpret_cast<const char*>(data),
                      static_cast<int>(len),
                      0,
                      reinterpret_cast<const sockaddr*>(&dst),
                      sizeof(dst));
    return sent == static_cast<int>(len);
}

void NetServer::TcpAcceptLoop() {
    while (running_) {
        sockaddr_in client_addr{};
        int addr_len = sizeof(client_addr);
        SOCKET c = accept(tcp_listen_sock_, reinterpret_cast<sockaddr*>(&client_addr), &addr_len);
        if (c == INVALID_SOCKET) {
            if (!running_) break;
            continue;
        }
        int nodelay = 1;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&nodelay), sizeof(nodelay));
        DWORD send_timeout_ms = 2000;
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&send_timeout_ms), sizeof(send_timeout_ms));
        DWORD recv_timeout_ms = 4000;
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&recv_timeout_ms), sizeof(recv_timeout_ms));
        int sndbuf = 1024 * 1024;
        setsockopt(c, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<const char*>(&sndbuf), sizeof(sndbuf));
        tcp_keepalive ka{};
        ka.onoff = 1;
        ka.keepalivetime = 5000;
        ka.keepaliveinterval = 1000;
        DWORD ka_bytes = 0;
        WSAIoctl(c, SIO_KEEPALIVE_VALS, &ka, sizeof(ka), nullptr, 0, &ka_bytes, nullptr, nullptr);
        HandleTcpClient(c, client_addr);
    }
}

void NetServer::HandleTcpClient(SOCKET client_sock, const sockaddr_in& client_addr) {
    {
        std::lock_guard<std::mutex> lock(tcp_send_mutex_);
        ++tcp_session_gen_;
        priority_send_queue_.clear();
        has_pending_clipboard_ = false;
        pending_clipboard_.clear();
        tcp_client_sock_.store(client_sock);
    }
    client_capabilities_ = 0;
    last_client_activity_us_.store(NowMicros(), std::memory_order_relaxed);
    client_connected_ = true;

    char ip_str[INET_ADDRSTRLEN]{};
    inet_ntop(AF_INET, &client_addr.sin_addr, ip_str, sizeof(ip_str));
    {
        std::lock_guard<std::mutex> lock(client_udp_mutex_);
        client_tcp_ipv4_ = static_cast<uint32_t>(client_addr.sin_addr.s_addr);
        client_ip_ = ip_str;
    }
    std::cout << "[NetServer] Client connected from " << ip_str << "\n";

    // Dead-client watchdog: active clients send 500ms UDP Pings even on static screens.
    // - After 3s of total TCP+UDP silence, allow a waiting new TCP connection to preempt the stale session.
    // - After 8s of total TCP+UDP silence, tear down the zombie session automatically so display/audio restore
    //   and the server returns to accept().
    constexpr uint64_t kStalePreemptSilenceUs = 3000000ULL;
    constexpr uint64_t kDeadClientTimeoutUs = 8000000ULL;

    while (running_) {
        const uint64_t now_us = NowMicros();
        const uint64_t last_us = last_client_activity_us_.load(std::memory_order_relaxed);
        const uint64_t silent_us = (now_us >= last_us) ? (now_us - last_us) : 0ULL;

        if (silent_us >= kDeadClientTimeoutUs) {
            std::cout << "[NetServer] Client " << ip_str << " timed out (no TCP/UDP activity for "
                      << (silent_us / 1000ULL) << "ms); closing stale session.\n";
            break;
        }

        WSAPOLLFD pfds[2]{};
        pfds[0].fd = client_sock;
        pfds[0].events = POLLRDNORM;
        ULONG nfds = 1;
        if (silent_us >= kStalePreemptSilenceUs && tcp_listen_sock_ != INVALID_SOCKET) {
            pfds[1].fd = tcp_listen_sock_;
            pfds[1].events = POLLRDNORM;
            nfds = 2;
        }

        const int poll_rc = WSAPoll(pfds, nfds, 500);
        if (!running_) {
            break;
        }
        if (poll_rc == SOCKET_ERROR) {
            break;
        }
        if (poll_rc == 0) {
            continue;
        }

        if ((pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 &&
            (pfds[0].revents & POLLRDNORM) == 0) {
            break;
        }

        if ((pfds[0].revents & POLLRDNORM) == 0) {
            if (nfds == 2 && (pfds[1].revents & POLLRDNORM) != 0) {
                const uint64_t latest_now = NowMicros();
                const uint64_t latest_last = last_client_activity_us_.load(std::memory_order_relaxed);
                const uint64_t latest_silent = (latest_now >= latest_last) ? (latest_now - latest_last) : 0ULL;
                if (latest_silent >= kStalePreemptSilenceUs) {
                    std::cout << "[NetServer] Incoming connection while active client " << ip_str
                              << " silent for " << (latest_silent / 1000ULL)
                              << "ms; preempting stale session.\n";
                    break;
                }
            }
            continue;
        }

        nn::proto::ControlHeader hdr{};
        if (!RecvAll(client_sock, &hdr, sizeof(hdr))) {
            break;
        }
        if (hdr.magic != nn::proto::kMagic || hdr.payload_len > 4 * 1024 * 1024) {
            break;
        }

        std::vector<uint8_t> payload(hdr.payload_len);
        if (hdr.payload_len > 0 && !RecvAll(client_sock, payload.data(), payload.size())) {
            break;
        }
        last_client_activity_us_.store(NowMicros(), std::memory_order_relaxed);

        switch (static_cast<nn::proto::ControlMsgType>(hdr.msg_type)) {
            case nn::proto::ControlMsgType::ClientHello: {
                if (payload.size() == sizeof(nn::proto::ClientHello)) {
                    nn::proto::ClientHello hello{};
                    std::memcpy(&hello, payload.data(), sizeof(hello));
                    client_capabilities_ = hello.capabilities;
                    {
                        std::lock_guard<std::mutex> lock(client_udp_mutex_);
                        client_udp_addr_ = client_addr;
                        client_udp_addr_.sin_port = htons(hello.client_udp_port);
                        has_client_udp_addr_ = true;
                    }
                    nn::proto::ServerHello sh = server_hello_;
                    sh.capabilities = server_capabilities_.load();
                    SendControlMessage(nn::proto::ControlMsgType::ServerHello, &sh, sizeof(sh));
                }
                break;
            }
            case nn::proto::ControlMsgType::StartStream: {
                if (payload.size() == sizeof(nn::proto::StreamConfig) && callbacks_.on_start_stream) {
                    nn::proto::StreamConfig cfg{};
                    std::memcpy(&cfg, payload.data(), sizeof(cfg));
                    callbacks_.on_start_stream(cfg);
                }
                break;
            }
            case nn::proto::ControlMsgType::StopStream: {
                const bool force_restore = (hdr.flags & nn::proto::kControlFlagForceRestoreDisplay) != 0;
                if (callbacks_.on_stop_stream) {
                    callbacks_.on_stop_stream(force_restore);
                }
                break;
            }
            case nn::proto::ControlMsgType::UpdateConfig: {
                if (payload.size() == sizeof(nn::proto::StreamConfig) && callbacks_.on_update_config) {
                    nn::proto::StreamConfig cfg{};
                    std::memcpy(&cfg, payload.data(), sizeof(cfg));
                    callbacks_.on_update_config(cfg);
                }
                break;
            }
            case nn::proto::ControlMsgType::RequestIdr: {
                if (callbacks_.on_request_idr) {
                    callbacks_.on_request_idr("tcp");
                }
                break;
            }
            case nn::proto::ControlMsgType::ClipboardText: {
                if (!payload.empty() &&
                    payload.size() <= nn::proto::kMaxClipboardTextBytes &&
                    callbacks_.on_clipboard_text) {
                    std::string text(reinterpret_cast<const char*>(payload.data()), payload.size());
                    callbacks_.on_clipboard_text(text);
                }
                break;
            }
            case nn::proto::ControlMsgType::PowerAction: {
                if (payload.size() == sizeof(nn::proto::PowerActionRequest)) {
                    nn::proto::PowerActionRequest req{};
                    std::memcpy(&req, payload.data(), sizeof(req));
                    nn::proto::PowerActionResponse resp{};
                    if (callbacks_.on_power_action) {
                        resp = callbacks_.on_power_action(req);
                    } else {
                        resp.accepted = 0;
                        resp.error_code = ERROR_NOT_SUPPORTED;
                    }
                    SendControlMessage(nn::proto::ControlMsgType::PowerActionAck, &resp, sizeof(resp));
                }
                break;
            }
            default:
                break;
        }
    }

    std::cout << "[NetServer] Client disconnected.\n";
    client_connected_ = false;
    client_capabilities_ = 0;
    {
        std::lock_guard<std::mutex> lock(client_udp_mutex_);
        has_client_udp_addr_ = false;
        client_tcp_ipv4_ = 0;
        client_ip_.clear();
    }
    shutdown(client_sock, SD_BOTH);
    {
        std::unique_lock<std::mutex> lock(tcp_send_mutex_);
        ++tcp_session_gen_;
        priority_send_queue_.clear();
        has_pending_clipboard_ = false;
        pending_clipboard_.clear();
        tcp_send_done_cv_.wait(lock, [&]() { return !tcp_sending_; });
        if (tcp_client_sock_.load() == client_sock) {
            tcp_client_sock_.store(INVALID_SOCKET);
        }
    }
    closesocket(client_sock);
    if (callbacks_.on_stop_stream) {
        callbacks_.on_stop_stream(false);
    }
}

std::string NetServer::ConnectedClientIp() const {
    std::lock_guard<std::mutex> lock(client_udp_mutex_);
    return client_ip_;
}

uint32_t NetServer::QueryClientRouteMtu() const {
    sockaddr_in dst{};
    {
        std::lock_guard<std::mutex> lock(client_udp_mutex_);
        if (!has_client_udp_addr_) {
            return 1500;
        }
        dst = client_udp_addr_;
    }

    DWORD if_index = 0;
    if (GetBestInterfaceEx(reinterpret_cast<sockaddr*>(&dst), &if_index) != NO_ERROR || if_index == 0) {
        return 1500;
    }

    // Prefer IPv4 layer NlMtu: Windows Wintun/WireGuard/Tailscale interfaces store the tunnel MTU
    // (e.g. 1420 / 1280) in MIB_IPINTERFACE_ROW::NlMtu, while link-layer MIB_IF_ROW2::Mtu may report 1500/65535.
    MIB_IPINTERFACE_ROW ip_row{};
    InitializeIpInterfaceEntry(&ip_row);
    ip_row.Family = AF_INET;
    ip_row.InterfaceIndex = if_index;
    if (GetIpInterfaceEntry(&ip_row) == NO_ERROR && ip_row.NlMtu >= 576 && ip_row.NlMtu <= 65535) {
        return static_cast<uint32_t>(ip_row.NlMtu);
    }

    MIB_IF_ROW2 row{};
    row.InterfaceIndex = if_index;
    if (GetIfEntry2(&row) == NO_ERROR && row.Mtu >= 576 && row.Mtu <= 65535) {
        return static_cast<uint32_t>(row.Mtu);
    }
    return 1500;
}

void NetServer::UdpRecvLoop() {
    // Elevate input/ping receiver thread to real-time Games MMCSS priority.
    DWORD task_idx = 0;
    HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Games", &task_idx);
    SyncThreadToInputDesktop();
    uint64_t last_desk_sync_us = NowMicros();

    std::vector<uint8_t> buf(2048);
    while (running_) {
        sockaddr_in from{};
        int from_len = sizeof(from);
        int n = recvfrom(udp_sock_,
                         reinterpret_cast<char*>(buf.data()),
                         static_cast<int>(buf.size()),
                         0,
                         reinterpret_cast<sockaddr*>(&from),
                         &from_len);
        if (n < static_cast<int>(sizeof(nn::proto::UdpHeader))) {
            if (!running_) break;
            continue;
        }

        const uint64_t now_us = NowMicros();
        if (now_us >= last_desk_sync_us + 250000ULL) {
            last_desk_sync_us = now_us;
            SyncThreadToInputDesktop();
        }

        nn::proto::UdpHeader uh{};
        std::memcpy(&uh, buf.data(), sizeof(uh));
        if (uh.magic != nn::proto::kMagic) {
            continue;
        }

        const bool is_probe_only = (uh.flags & nn::proto::kUdpFlagProbeOnly) != 0;

        // Refresh active client UDP endpoint only for non-probe traffic originating from the connected client's IP.
        bool from_active_client = false;
        {
            std::lock_guard<std::mutex> lock(client_udp_mutex_);
            if (client_connected_ &&
                client_tcp_ipv4_ != 0 &&
                static_cast<uint32_t>(from.sin_addr.s_addr) == client_tcp_ipv4_) {
                from_active_client = true;
                if (!is_probe_only) {
                    client_udp_addr_ = from;
                    has_client_udp_addr_ = true;
                    last_client_activity_us_.store(now_us, std::memory_order_relaxed);
                }
            }
        }

        const uint8_t* body = buf.data() + sizeof(uh);
        const size_t body_len = static_cast<size_t>(n) - sizeof(uh);

        switch (static_cast<nn::proto::UdpPacketType>(uh.packet_type)) {
            case nn::proto::UdpPacketType::MouseMoveAbs:
                if (!from_active_client || is_probe_only) break;
                if (body_len == sizeof(nn::proto::MouseMoveAbsPacket) && callbacks_.on_mouse_abs) {
                    nn::proto::MouseMoveAbsPacket p{};
                    std::memcpy(&p, body, sizeof(p));
                    callbacks_.on_mouse_abs(p);
                }
                break;
            case nn::proto::UdpPacketType::MouseMoveRel:
                if (!from_active_client || is_probe_only) break;
                if (body_len == sizeof(nn::proto::MouseMoveRelPacket) && callbacks_.on_mouse_rel) {
                    nn::proto::MouseMoveRelPacket p{};
                    std::memcpy(&p, body, sizeof(p));
                    callbacks_.on_mouse_rel(p);
                }
                break;
            case nn::proto::UdpPacketType::MouseButton:
                if (!from_active_client || is_probe_only) break;
                if (body_len == sizeof(nn::proto::MouseButtonPacket) && callbacks_.on_mouse_btn) {
                    nn::proto::MouseButtonPacket p{};
                    std::memcpy(&p, body, sizeof(p));
                    callbacks_.on_mouse_btn(p);
                }
                break;
            case nn::proto::UdpPacketType::MouseWheel:
                if (!from_active_client || is_probe_only) break;
                if (body_len == sizeof(nn::proto::MouseWheelPacket) && callbacks_.on_mouse_wheel) {
                    nn::proto::MouseWheelPacket p{};
                    std::memcpy(&p, body, sizeof(p));
                    callbacks_.on_mouse_wheel(p);
                }
                break;
            case nn::proto::UdpPacketType::KeyEvent:
                if (!from_active_client || is_probe_only) break;
                if (body_len == sizeof(nn::proto::KeyEventPacket) && callbacks_.on_key) {
                    nn::proto::KeyEventPacket p{};
                    std::memcpy(&p, body, sizeof(p));
                    callbacks_.on_key(p);
                }
                break;
            case nn::proto::UdpPacketType::GamepadState:
                if (!from_active_client || is_probe_only) break;
                if (body_len == sizeof(nn::proto::GamepadStatePacket) && callbacks_.on_gamepad) {
                    nn::proto::GamepadStatePacket p{};
                    std::memcpy(&p, body, sizeof(p));
                    callbacks_.on_gamepad(p);
                }
                break;
            case nn::proto::UdpPacketType::Ping:
                if (body_len == sizeof(nn::proto::PingPacket)) {
                    uint8_t pong_buf[sizeof(nn::proto::UdpHeader) + sizeof(nn::proto::PingPacket)];
                    nn::proto::UdpHeader ph = uh;
                    ph.packet_type = static_cast<uint8_t>(nn::proto::UdpPacketType::Pong);
                    nn::proto::PingPacket pp{};
                    std::memcpy(&pp, body, sizeof(pp));
                    pp.server_recv_ts_us = NowMicros();
                    std::memcpy(pong_buf, &ph, sizeof(ph));
                    std::memcpy(pong_buf + sizeof(ph), &pp, sizeof(pp));
                    sendto(udp_sock_,
                           reinterpret_cast<const char*>(pong_buf),
                           sizeof(pong_buf),
                           0,
                           reinterpret_cast<const sockaddr*>(&from),
                           from_len);
                }
                break;
            case nn::proto::UdpPacketType::VideoFeedback:
                if (!from_active_client || is_probe_only) break;
                if (body_len == sizeof(nn::proto::VideoFeedbackPacket)) {
                    nn::proto::VideoFeedbackPacket fb{};
                    std::memcpy(&fb, body, sizeof(fb));
                    if (fb.request_idr && callbacks_.on_request_idr) {
                        callbacks_.on_request_idr("udp");
                    }
                }
                break;
            default:
                break;
        }
    }

    if (mmcss) {
        AvRevertMmThreadCharacteristics(mmcss);
    }
}

} // namespace nn::win
