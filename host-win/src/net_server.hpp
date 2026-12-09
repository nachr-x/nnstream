#pragma once

#include "nnstream/protocol.hpp"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <winsock2.h>
#include <ws2tcpip.h>

namespace nn::win {

struct ServerCallbacks {
    std::function<void(const nn::proto::StreamConfig&)> on_start_stream;
    std::function<void(bool force_restore_display)> on_stop_stream;
    std::function<void(const nn::proto::StreamConfig&)> on_update_config;
    std::function<void(const char* source)> on_request_idr;
    std::function<void(const nn::proto::MouseMoveAbsPacket&)> on_mouse_abs;
    std::function<void(const nn::proto::MouseMoveRelPacket&)> on_mouse_rel;
    std::function<void(const nn::proto::MouseButtonPacket&)> on_mouse_btn;
    std::function<void(const nn::proto::MouseWheelPacket&)> on_mouse_wheel;
    std::function<void(const nn::proto::KeyEventPacket&)> on_key;
    std::function<void(const nn::proto::GamepadStatePacket&)> on_gamepad;
    std::function<void(const std::string&)> on_clipboard_text;
    std::function<nn::proto::PowerActionResponse(const nn::proto::PowerActionRequest&)> on_power_action;
};

class NetServer {
public:
    NetServer();
    ~NetServer();

    bool Start(uint16_t control_port,
               uint16_t media_port,
               const nn::proto::ServerHello& server_hello,
               ServerCallbacks callbacks,
               std::string& out_error);
    void Stop();
    void UpdateServerCapabilities(uint32_t capabilities);

    bool SendUdpToClient(const uint8_t* data, size_t len);
    bool SendControlMessage(nn::proto::ControlMsgType type, const void* payload, uint32_t payload_len);
    bool SendCursorShape(const nn::proto::CursorShapeHeader& hdr, const std::vector<uint8_t>& bgra_pixels);
    bool SendCursorPosition(const nn::proto::CursorPositionSync& pos);
    bool SendGamepadRumble(const nn::proto::GamepadRumble& rumble);
    bool SendDisplayColorInfo(const nn::proto::DisplayColorInfo& info);
    bool SendClipboardText(const std::string& utf8_text);

    bool HasConnectedClient() const { return client_connected_.load(); }
    bool ClientSupportsClipboardText() const {
        return (client_capabilities_.load() & nn::proto::kCapClipboardText) != 0;
    }
    std::string ConnectedClientIp() const;
    // Queries the Windows outgoing network interface MTU for the currently connected client.
    // Returns 1500 if unavailable.
    uint32_t QueryClientRouteMtu() const;

private:
    struct QueuedControlMsg {
        nn::proto::ControlMsgType type;
        std::vector<uint8_t> payload;
    };

    void TcpAcceptLoop();
    void TcpSendLoop();
    void HandleTcpClient(SOCKET client_sock, const sockaddr_in& client_addr);
    void UdpRecvLoop();
    static bool RecvAll(SOCKET sock, void* buf, size_t len);
    static bool SendAll(SOCKET sock, const void* buf, size_t len);

    std::atomic<bool> running_{false};
    std::atomic<bool> client_connected_{false};
    std::atomic<uint32_t> client_capabilities_{0};
    std::atomic<uint64_t> last_client_activity_us_{0};

    SOCKET tcp_listen_sock_ = INVALID_SOCKET;
    std::atomic<SOCKET> tcp_client_sock_{INVALID_SOCKET};
    SOCKET udp_sock_ = INVALID_SOCKET;

    std::mutex tcp_send_mutex_;
    std::condition_variable tcp_send_cv_;
    std::condition_variable tcp_send_done_cv_;
    std::deque<QueuedControlMsg> priority_send_queue_;
    bool has_pending_clipboard_ = false;
    std::string pending_clipboard_;
    uint64_t tcp_session_gen_ = 0;
    bool tcp_sending_ = false;

    mutable std::mutex client_udp_mutex_;
    sockaddr_in client_udp_addr_{};
    bool has_client_udp_addr_ = false;
    uint32_t client_tcp_ipv4_ = 0;
    std::string client_ip_;

    nn::proto::ServerHello server_hello_{};
    std::atomic<uint32_t> server_capabilities_{0};
    ServerCallbacks callbacks_{};

    std::thread tcp_thread_;
    std::thread tcp_send_thread_;
    std::thread udp_thread_;
};

} // namespace nn::win
