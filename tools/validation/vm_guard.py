import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
LIST = os.path.join(ROOT, 'tools', 'validation', 'SandboxVm', 'hardware-list.json')
HOW = ('From an administrator PowerShell run: tools\\validation\\SandboxVm\\Invoke-IsolatedValidation.ps1 -Command python,<this script>,<its arguments>. '
       'A suite on tools\\validation\\SandboxVm\\hardware-list.json runs on the PC itself only through tools\\validation\\SandboxVm\\Invoke-HardwareSuite.ps1 while no validation VM is running.')
PRETEND = os.environ.get('ROO_INDUSTRIES_VALIDATION_PRETEND_HOST') == '1'


def machine_value(path, name):
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, path) as key:
            return winreg.QueryValueEx(key, name)[0]
    except OSError:
        return None


def throwaway_windows():
    bios = r'HARDWARE\DESCRIPTION\System\BIOS'
    if PRETEND or machine_value(bios, 'SystemManufacturer') != 'Microsoft Corporation' or machine_value(bios, 'SystemProductName') != 'Virtual Machine':
        return False
    image = machine_value(r'SYSTEM\CurrentControlSet\Control\Session Manager\Environment', 'ImageOS')
    return machine_value(r'SOFTWARE\RooIndustriesValidationGuest', 'Guest') == 1 or str(image or '').startswith('win')


def hardware_run():
    name = os.environ.get('ROO_INDUSTRIES_HARDWARE_JOB', '')
    if not re.fullmatch(r'Global\\RooIndustriesHardwareRun-[0-9a-f]{32}', name):
        return False
    import ctypes
    from ctypes import wintypes
    kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
    kernel32.OpenJobObjectW.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCWSTR]
    kernel32.OpenJobObjectW.restype = wintypes.HANDLE
    kernel32.IsProcessInJob.argtypes = [wintypes.HANDLE, wintypes.HANDLE, ctypes.POINTER(wintypes.BOOL)]
    kernel32.GetCurrentProcess.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    job = kernel32.OpenJobObjectW(4, False, name)
    if not job:
        return False
    try:
        inside = wintypes.BOOL()
        return bool(kernel32.IsProcessInJob(kernel32.GetCurrentProcess(), job, ctypes.byref(inside)) and inside.value)
    finally:
        kernel32.CloseHandle(job)


def hardware_entry(relative):
    with open(LIST, encoding='utf-8') as handle:
        return next((suite for suite in json.load(handle)['suites'] if suite['suite'] == relative.replace('\\', '/')), None)


def pc_driver():
    return hardware_entry(os.path.relpath(os.path.abspath(sys.argv[0]), ROOT).replace(os.sep, '/'))


if sys.platform == 'win32' and not throwaway_windows() and not hardware_run():
    sys.exit('This validation code runs only inside the throwaway validation VM, never on this PC. ' + HOW)
