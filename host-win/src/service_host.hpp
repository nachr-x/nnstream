#pragma once

#include <string>

namespace nn::win {

// Enters Windows Service Control Manager dispatch loop (invoked with --service).
int RunServiceMode();

// Service installation / lifecycle helpers (require Administrator privileges).
bool InstallWindowsService(bool auto_start, std::string& out_error);
bool UninstallWindowsService(std::string& out_error);
bool StartWindowsService(std::string& out_error);
bool StopWindowsService(std::string& out_error);

// Queries whether nnStreamService exists, is running, or has SERVICE_AUTO_START.
bool IsWindowsServiceInstalled();
bool IsWindowsServiceRunning();
bool QueryWindowsServiceAutoStart(bool& out_auto_start);
bool SetWindowsServiceAutoStart(bool auto_start, std::string& out_error);

} // namespace nn::win
