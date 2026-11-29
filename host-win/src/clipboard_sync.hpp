#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>

#include <windows.h>

namespace nn::win {

/// Dedicated plain-text clipboard monitor and writer for the Windows host worker.
/// Runs its own Win32 message-only window pinned to winsta0\default so clipboard
/// notifications remain reliable across Lock Screen / UAC desktop switches.
class ClipboardSync {
public:
    using LocalTextCallback = std::function<void(const std::string& utf8_lf)>;

    ClipboardSync() = default;
    ~ClipboardSync();

    ClipboardSync(const ClipboardSync&) = delete;
    ClipboardSync& operator=(const ClipboardSync&) = delete;

    bool Start(LocalTextCallback on_local_text);
    void Stop();

    void SetEnabled(bool enabled);
    void ApplyRemoteText(const std::string& utf8_text);

private:
    void ThreadMain(HINSTANCE hinst, HANDLE ready_event, bool* out_ok);
    static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);
    LRESULT HandleMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);

    void HandleSetEnabled(bool enabled);
    void HandleApplyRemoteText();
    void HandleLocalClipboardUpdate();

    LocalTextCallback on_local_text_;
    std::atomic<bool> running_{false};
    std::atomic<bool> enabled_{false};

    std::mutex hwnd_mutex_;
    HWND hwnd_ = nullptr;

    std::mutex pending_mutex_;
    std::string pending_remote_text_;

    // Accessed strictly on the clipboard message thread:
    DWORD baseline_seq_ = 0;
    DWORD last_self_written_seq_ = 0;
    bool has_remote_echo_guard_ = false;
    uint64_t remote_echo_hash_ = 0;
    size_t remote_echo_len_ = 0;
    ULONGLONG remote_echo_expires_ms_ = 0;

    std::thread thread_;
};

} // namespace nn::win
