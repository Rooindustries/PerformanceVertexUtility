import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
LIST = os.path.join(ROOT, 'tools', 'validation', 'SandboxVm', 'hardware-list.json')
HOW = ('From an administrator PowerShell run: tools\\validation\\SandboxVm\\Invoke-IsolatedValidation.ps1 -Command python,<this script>,<its arguments>. '
       'A suite on tools\\validation\\SandboxVm\\hardware-list.json runs on the PC itself only through tools\\validation\\SandboxVm\\Invoke-HardwareSuite.ps1 after a start with the hypervisor off.')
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
    lock = os.path.join(os.environ.get('ProgramData', ''), 'RooIndustriesHardwareRun.lock')
    if PRETEND or not os.path.isfile(lock):
        return False
    try:
        open(lock, 'rb').close()
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def hardware_entry(relative):
    with open(LIST, encoding='utf-8') as handle:
        return next((suite for suite in json.load(handle)['suites'] if suite['suite'] == relative.replace('\\', '/')), None)


def pc_driver():
    entry = os.path.relpath(os.path.abspath(sys.argv[0]), ROOT).replace(os.sep, '/')
    if entry == 'tools/validation/windows_ssh.py':
        return None
    suite = hardware_entry(entry)
    if suite:
        return suite
    sys.exit('This program drives a Windows PC over SSH, which would run validation on that PC outside the throwaway validation VM. '
             'Run the suite on the PC with tools\\validation\\SandboxVm\\Invoke-IsolatedValidation.ps1 instead, '
             'or add it to tools/validation/SandboxVm/hardware-list.json after it failed in the VM for a hardware reason.')


if sys.platform == 'win32' and not throwaway_windows() and not hardware_run():
    sys.exit('This validation code runs only inside the throwaway validation VM, never on this PC. ' + HOW)
