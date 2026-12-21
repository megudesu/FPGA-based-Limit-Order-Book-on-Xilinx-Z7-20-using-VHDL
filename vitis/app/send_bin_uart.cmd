@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0send_bin_uart.ps1" %*
