import argparse
import base64
import json
import re
from pathlib import Path

import setting_texts

ROOT = Path(__file__).resolve().parents[2]
OUTPUT = ROOT / 'docs/internal/frontend/RooIndustries.OptimizationSuite.App/Assets/Tweaks/presentation.json'
NETWORK = {
    'NetworkThrottlingIndex': ('Network traffic scheduling', 'Adjust how Windows balances network traffic with games and media.', 'Connection', {10: 'Windows balance', 4294967295: 'No traffic limit'}),
    'FastSendDatagramThreshold': ('Real-time network traffic', 'Adjust a connection preference used by apps that send frequent updates.', 'Connection', {64000: 'Use real-time preference'}),
    'NonBestEffortLimit': ('App bandwidth reservations', 'Choose whether apps can reserve part of your connection.', 'Connection', {0: 'No app reservations'}),
    '*EEE': ('Ethernet power saving', 'Reduce adapter power use when traffic is low. This can affect connection response.', 'Adapter', {'1': 'Enabled', '0': 'Disabled'}),
    '*InterruptModeration': ('Adapter responsiveness', 'Balance connection responsiveness and processor use. The best choice depends on your adapter.', 'Adapter', {'1': 'Balanced', '0': 'Lower delay preference'}),
    'DisableTaskOffload': ('Network processing', 'Choose how network work is shared with your adapter. This can affect processor use and throughput.', 'Adapter', {1: 'Use Windows processing'}),
    'TCPNoDelay': ('Small transfer responsiveness', 'Adjust responsiveness for apps that send frequent small updates. Applies to TCP connections.', 'Connection', {1: 'Send small updates promptly'}),
    'TcpAckFrequency': ('Connection response timing', 'Adjust a response preference for latency-sensitive TCP apps.', 'Connection', {1: 'Prompt responses'}),
    'NetbiosOptions': ('Older network compatibility', 'Support older PCs and shared devices. Disabling this can affect older local networks.', 'Local network', {0: 'Follow network configuration', 2: 'Disabled'}),
    'EnableMulticast': ('Local computer discovery', 'Find nearby computers by name. Some local sharing setups need this feature.', 'Local network', {0: 'Disabled', 1: 'Enabled'}),
    'DisabledComponents': ('Internet protocol preference', 'Choose a connection compatibility preference. Disabling IPv6 can affect apps and networks that need it.', 'Connection', {0: 'Windows default', 32: 'Prefer IPv4', 1: 'Disable IPv6 tunnels', 255: 'Disable IPv6 except loopback'}),
    'NoActiveProbe': ('Internet connection checks', 'Let Windows check whether this PC has internet access. Some sign-in pages and apps rely on the result.', 'Connection', {1: 'Disable active checks', 0: 'Enable active checks'}),
    'AutoConnectAllowedOEM': ('Automatic Wi-Fi connections', 'Control an older Windows Wi-Fi connection preference. Current Windows versions may no longer use it.', 'Wireless', {0: 'Disabled'}),
    'FeatureStates': ('Wi-Fi sharing preferences', 'Control legacy Wi-Fi sharing choices. These features are no longer part of current Windows versions.', 'Wireless', {}),
    'DODownloadMode': ('Share update downloads', 'Choose whether Windows shares update downloads with other PCs. Sharing can use upload bandwidth.', 'Connection', {0: 'Direct downloads only', 3: 'Share across the internet'}),
    'DnsOverHttpsMode': ('Edge encrypted DNS', 'Choose how Microsoft Edge protects website lookups.', 'DNS', {'off': 'Off', 'automatic': 'Allow unencrypted fallback', 'secure': 'Encrypted lookups only'}),
}
NATIVE_NETWORK = {
    ('network-adapter', 'lso'): ('Large upload handling', 'Adjust how larger uploads are handled. Support and performance depend on the adapter.', 'Adapter'),
    ('network-adapter', 'rsc'): ('Download processing', 'Balance download throughput and processor use on supported adapters.', 'Adapter'),
    ('network-adapter', 'ipv6-binding'): ('IPv6 on active connections', 'Use IPv6 on the active network adapters. Turning it off can interrupt apps or networks that depend on it.', 'Connection'),
    ('teredo', 'type'): ('Game network compatibility', 'Support multiplayer and party connections that need this compatibility feature. Turning it off can affect those apps.', 'Connection'),
}
WINDOWS_DEFAULTS = {
    ('SYSTEM\\CurrentControlSet\\Services\\Tcpip\\Parameters\\Interfaces', 'NameServer'): '',
    ('SYSTEM\\CurrentControlSet\\Control', 'SvcHostSplitThresholdInKB'): 0x380000,
    ('.Default\\Control Panel\\Keyboard', 'InitialKeyboardIndicators'): '2147483648',
    ('SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\ContentDeliveryManager', 'SubscribedContent-338389Enabled'): 1,
    ('SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\ContentDeliveryManager', 'SoftLandingEnabled'): 1,
}
BUILT_IN_DOH = {'1.1.1.1', '1.0.0.1', '2606:4700:4700::1111', '2606:4700:4700::1001', '8.8.8.8', '8.8.4.4', '2001:4860:4860::8888', '2001:4860:4860::8844', '9.9.9.9', '149.112.112.112', '2620:fe::fe', '2620:fe::9'}
EXPLOIT = ' (exploit protection)'
SECURITY = {
    ('defender', 'SubmitSamplesConsent'): ('Send suspicious files to Microsoft (Defender)', "Microsoft Defender can send files it isn't sure about to Microsoft for a closer look. Windows default sends files that are unlikely to hold personal data and asks before sending others. Never send keeps every file on this PC, but it also stops Defender from blocking brand-new threats on first sight."),
    ('mitigations', 'Aslr.BottomUp'): ('Randomize memory allocations' + EXPLOIT, "Puts each program's memory at less predictable spots, so attacks have a harder time finding what they target. In Windows Security: Randomize memory allocations (Bottom-up ASLR)."),
    ('mitigations', 'Dep.Enable'): ('Block code from running in data memory' + EXPLOIT, 'Stops programs from running code out of memory meant only for data, a common attack trick. 64-bit programs always have this on, so it only changes 32-bit programs. In Windows Security: Data Execution Prevention (DEP).'),
    ('mitigations', 'Aslr.HighEntropy'): ('Wider memory randomization for 64-bit programs' + EXPLOIT, 'Gives 64-bit programs a much larger range of random memory spots, which makes memory attacks harder. In Windows Security: High-entropy ASLR.'),
    ('mitigations', 'Sehop.Enable'): ('Check crash handlers before they run' + EXPLOIT, "Makes sure a program's error handling hasn't been tampered with before Windows runs it. Only 32-bit programs use this kind of error handling. In Windows Security: Validate exception chains (SEHOP)."),
    ('mitigations', 'Cfg.Enable'): ('Control Flow Guard' + EXPLOIT, 'Checks where programs jump in their code and stops attacks from sending a program to code it was never meant to run. In Windows Security: Control flow guard (CFG).'),
    ('mitigations', 'StrictHandle.Enable'): ('Close programs that misuse system handles' + EXPLOIT, "Ends a program right away when it uses a Windows handle that isn't valid, instead of letting it carry on. Windows Security shows this only for each app, under Program settings: Validate handle usage."),
    ('mitigations', 'ExtensionPoint.DisableExtensionPoints'): ('Block old-style add-ins from loading into programs' + EXPLOIT, 'Stops older kinds of add-ins from loading themselves into every program. Windows Security shows this only for each app, under Program settings: Disable extension points.'),
    ('mitigations', 'Aslr.ForceRelocateImages'): ('Move every program to a new memory spot' + EXPLOIT, "Moves programs to a new memory spot even when they weren't built for it. With Randomize memory allocations on, that spot is hard to predict. Some older programs may not start. In Windows Security: Force randomization for images (Mandatory ASLR)."),
    ('mitigations', 'FontDisable.Audit'): ('Log untrusted font loads' + EXPLOIT, "Writes to Windows' event log when a program loads a font from outside the Windows fonts folder. It only logs; nothing is blocked. Windows Security shows this only for each app, under Program settings: Block untrusted fonts, audit mode."),
    ('mitigations', 'DynamicCode.Audit'): ('Log code created while programs run' + EXPLOIT, "Writes to Windows' event log when a program creates or changes code in memory as it runs. It only logs; nothing is blocked. Windows Security shows this only for each app, under Program settings: Arbitrary code guard (ACG), audit mode."),
    ('mitigations', 'ImageLoad.AuditRemoteImageLoads'): ('Log programs loading files from network shares' + EXPLOIT, "Writes to Windows' event log when a program loads a code file from another PC on the network. It only logs; nothing is blocked. Windows Security shows this only for each app, under Program settings: Block remote images, audit mode."),
    ('mitigations', 'Dep.EmulateAtlThunks'): ('Keep older programs working with data protection' + EXPLOIT, 'Lets older programs built on a common Windows code library keep running while data memory protection is on. Windows Security shows this only for each app, under Program settings: Enable ATL thunk emulation, part of Data Execution Prevention (DEP).'),
    ('mitigations', 'Cfg.SuppressExports'): ('Block direct jumps into shared functions' + EXPLOIT, "Tightens Control flow guard so attacks can't jump straight into a program's shared functions. Windows Security doesn't show this setting."),
    ('mitigations', 'DynamicCode.BlockDynamicCode'): ('Block code created while programs run' + EXPLOIT, 'Stops programs from creating or changing code in memory as they run. Browsers and some games rely on this and may not start. Windows Security shows this only for each app, under Program settings: Arbitrary code guard (ACG).'),
    ('mitigations', 'ImageLoad.BlockRemoteImageLoads'): ('Block programs loading files from network shares' + EXPLOIT, 'Stops programs from loading code files from another PC on the network. Windows Security shows this only for each app, under Program settings: Block remote images.'),
}
SOURCE_GROUP = re.compile(r' - (?:Disable(?: And Remove)?|Enable|Debloat|Set to (?:Manual|Best Performance))(?=:|$)')
OFF_LABELS = {'On (1)': 'Off (1)', 'Off (0)': 'On (0)'}
BLOCKED_LABELS = {'On (1)': 'Blocked (1)', 'Off (0)': 'Allowed (0)'}
HIDDEN_LABELS = {'On (1)': 'Hidden (1)', 'Off (0)': 'Shown (0)'}
RAW_LABELS = {'On (1)': '1', 'Off (0)': '0'}
PLAIN_NAMES = {
    'windows.faaeee4eb9a3c4a0': (None, RAW_LABELS),
    'windows.4eea42c34823699b': (None, RAW_LABELS),
    'windows.85d652fd4834d729': (None, RAW_LABELS),
    'windows.5def080487a3a583': (None, RAW_LABELS),
    'windows.f736ec652cbeba77': (None, RAW_LABELS),
    'windows.b9588d8d21303ffe': (None, RAW_LABELS),
    'windows.ace5da5cbef46267': (None, RAW_LABELS),
    'windows.11f19fdb926f9d81': (None, RAW_LABELS),
    'windows.a37f2d7904b12d56': ('Memory Integrity', {}),
    'windows.4507a73b6ce058e6': ('Memory Integrity owner record', {'Was Enabled By: 0': 'Cleared (0)'}),
    'windows.ebcb7d7c938e041a': ('Virtualization-based security (VBS)', {}),
    'windows.1a312f189b5815d5': ('VBS opt-out for Hyper-V', {}),
    'windows.22bf56124768d4a0': ('VBS security hardware requirement', {}),
    'windows.ebdd8782dfaaa8f9': ('Credential Guard (Device Guard setting)', {}),
    'windows.d47c42ef436fb54a': ('Secure Launch (Device Guard setting)', {}),
    'windows.828d4b1f887bfaad': ('Credential Guard', {}),
    'windows.bd24cb899aeebe80': ('Secure Launch', {}),
    'windows.f6deda9293f22576': ('Credential Guard (LSA setting)', {}),
    'windows.dadbb9f2b31a9392': ('Graphics memory isolation (IOMMU)', RAW_LABELS),
    'windows.f621c6877f2af1d1': ('Windows hypervisor', {}),
    'windows.0c2df5b4c9887da8': ('Spectre and Meltdown protections', {'Feature Settings Override: 3': 'Off (3)'}),
    'windows.f5bf7a12d3552d6f': ('Spectre and Meltdown override', {'Feature Settings Override Mask: 3': 'On (3)'}),
    'windows.1a69d80726d2b2e9': ('Meet Now on the taskbar', HIDDEN_LABELS),
    'windows.b7b2aa3504d6d901': ('Meet Now on the taskbar', HIDDEN_LABELS),
    'windows.7bda9e5cfa89eefe': ('AI actions in File Explorer', HIDDEN_LABELS),
    'windows.c150b935cde96fa8': ('AI features in Notepad', OFF_LABELS),
    'windows.6db1de7ba4f067b5': ('AI-powered image fill in Microsoft Paint', OFF_LABELS),
    'windows.182c25d57c5b8a24': ('Cocreator in Microsoft Paint', OFF_LABELS),
    'windows.e1a6b211ff0b9ce4': ('Image Creator in Microsoft Paint', OFF_LABELS),
    'windows.59cff5b16fd42835': ('Click to Do', OFF_LABELS),
    'windows.ed2018dc997830ac': ('Settings agent', OFF_LABELS),
    'windows.541bd8afc6cb07ff': ('Windows Copilot', OFF_LABELS),
    'windows.9d3ad55111499035': ('Windows Copilot', OFF_LABELS),
    'windows.3be7901c508eaf73': ('Office telemetry', OFF_LABELS),
    'windows.76660aa4f3c01856': ('Office first-run movie', OFF_LABELS),
    'windows.ef71ce44f921c073': ('Password reveal button', HIDDEN_LABELS),
    'windows.5abdb03e30b7ebc9': ('Sign-in screen blur', OFF_LABELS),
    'windows.e07ab726e81b26fd': ('Lock screen camera', OFF_LABELS),
    'windows.389efb50bc4b96f7': ('Lock screen', HIDDEN_LABELS),
    'windows.ca21070803421d26': ('Remote connections to this PC', BLOCKED_LABELS),
    'windows.4ce4621fc1e01c88': ('OneDrive network access before sign-in', BLOCKED_LABELS),
    'windows.dd1e61e82d77e390': ('Internet access for Windows Media DRM', BLOCKED_LABELS),
    'windows.e01590b6f9a8983f': ('KMS activation checks with Microsoft', OFF_LABELS),
    'windows.bdb2fcaa93d521b5': ('Malware infection reporting', OFF_LABELS),
    'windows.ea7cf01cc96bc10b': ('Sensors for location and orientation', OFF_LABELS),
    'windows.4ef312bab5dad406': ('Handwriting data sharing', OFF_LABELS),
    'windows.aff6006ea07bc831': ('Handwriting error reports', OFF_LABELS),
    'windows.9a3ceb91b2ff8afc': ('Learning from your handwriting', OFF_LABELS),
    'windows.eb94d28ca695e7f3': ('Learning from your typing', OFF_LABELS),
    'windows.193616ceb9ea1efa': ('Diagnostic log collection', OFF_LABELS),
    'privacy.feedback-prompts': ('Feedback prompts', OFF_LABELS),
    'windows.637e98d8557d7382': ('Feedback notifications', OFF_LABELS),
    'windows.247e2d0768d0c4d6': ('OneSettings downloads', OFF_LABELS),
    'windows.7c879da8cd8b0870': ('Windows Error Reporting', OFF_LABELS),
    'windows.3c1b3b1e527115f3': ('Location services', OFF_LABELS),
    'windows.b60cdb1b7fdbc4f3': ('Location scripting', OFF_LABELS),
    'windows.239439d2ee35c20d': ('Windows location provider', OFF_LABELS),
    'windows.71a5a58f9ef533e8': ('Background apps', OFF_LABELS),
    'windows.75800f3d9de3671e': ('Automatic Maintenance', OFF_LABELS),
    'windows.ae822398a59f3c91': ('Web search in Windows Search', OFF_LABELS),
    'windows.a88c1cc25dcd38c3': ('Search box suggestions', OFF_LABELS),
    'windows.fed8ea1980feb6e6': ('Search box suggestions', OFF_LABELS),
    'windows.1fdae84413ebcc1d': ('Office.com files in File Explorer', HIDDEN_LABELS),
    'windows.8a38fb053db5c069': ('Windows Spotlight icon on the desktop', HIDDEN_LABELS),
    'windows.9ba2fc5ad6c98df6': ('Windows Spotlight features', OFF_LABELS),
    'windows.96a972dd72c00333': ('Third-party suggestions in Windows Spotlight', OFF_LABELS),
    'windows.96eb2b41306db7d1': ('Cloud optimized content', OFF_LABELS),
    'windows.754cf7d389bb7a2a': ('Consumer account content', OFF_LABELS),
    'windows.508bbe88d85212c0': ('Recommended section in Start', HIDDEN_LABELS),
    'windows.554e95a2edd62fbc': ('Recommended section in Start', HIDDEN_LABELS),
    'windows.452a78b8ea406897': ('Hibernate option in the power menu', HIDDEN_LABELS),
    'windows.69db91a7c17867c9': ('Installation of PC Health Check', BLOCKED_LABELS),
    'windows.d321f50cec571b04': ('Windows Platform Binary Table (WPBT)', OFF_LABELS),
    'windows.09f86440438b2b8e': ('Microphone audio enhancements', OFF_LABELS),
    'windows.aaa540980436f504': ('Speaker audio enhancements', OFF_LABELS),
    'windows.58861121bb8b3ad6': ('Device co-installers', OFF_LABELS),
    'windows.b6502620eeb0dc2f': ('Device metadata downloads', BLOCKED_LABELS),
    'windows.d33d9e62cf06c4ab': ('Device companion app and metadata downloads', BLOCKED_LABELS),
    'windows.481ea88a0a9d986a': ('Driver search on Windows Update', OFF_LABELS),
    'windows.7ef93bb6784cada0': ('Drivers in Windows Update', BLOCKED_LABELS),
    'windows.de49cf9b77004f03': ('Drivers in Windows Update', BLOCKED_LABELS),
    'windows.4a788482e013cb6a': ('Drivers in Windows Update', BLOCKED_LABELS),
    'windows.72fcf05d8d3eb1d2': ('Access to all Windows Update features', BLOCKED_LABELS),
    'windows.2a1931b173ebdd03': ('"Install updates and shut down" as the default', OFF_LABELS),
    'windows.688e74d55d4d1c6a': ('"Install updates and shut down" as the default', OFF_LABELS),
    'windows.afc9a1a923dc6c65': ('Multi-Plane Overlay (MPO)', OFF_LABELS),
    'windows.9a7f4d6928b21954': ('Brave News', OFF_LABELS),
    'windows.6b3aa23aaa157f74': ('Brave Rewards', OFF_LABELS),
    'windows.2798eafc53775495': ('Brave Talk', OFF_LABELS),
    'windows.8b55b8d9de3ee04e': ('Brave VPN', OFF_LABELS),
    'windows.b74eb85ccfdd9af1': ('Brave Wallet', OFF_LABELS),
    'windows.a5176e23e48cf55f': ('Tor in Brave', OFF_LABELS),
    'windows.71e22a554a5cb947': ('Logitech download folder writes', {'Enabled': 'Blocked', 'Disabled': 'Allowed'}),
    'windows.8b62dd6b9bb40df7': ('Razer download folder writes', {'Enabled': 'Blocked', 'Disabled': 'Allowed'}),
    'windows.553b5f6e978fe382': ('Moving the Windows kernel and drivers to disk', OFF_LABELS),
    'windows.d2bfe18a6b3f5d99': ('Crash dump collection', {'On (1)': 'Limited (1)'}),
    'windows.50bd3b2d47c9e7b3': ('Do Not Track requests in the old Microsoft Edge', {}),
    'windows.d09ccd0fee309f49': ('Windows tips', {'On (1)': 'Off (1)', 'On for this user': 'Off for this user'}),
    'windows.7a5a7438fd4441bd': ('Office diagnostic data level', RAW_LABELS),
    'windows.1aba5d3678f141eb': ('Taskbar web results tuned for screen readers', {}),
    'windows.858f06d3db1fb866': ('Bluetooth pairing', RAW_LABELS),
    'windows.bba5c1b83c82738d': ('Privacy settings notice on first run', RAW_LABELS),
    'windows.bdfb246641247eca': ('Upgrade delay period', RAW_LABELS),
    'windows.84ddfaeffd385d50': (None, RAW_LABELS),
    'windows.190ec8140565cdbe': (None, RAW_LABELS),
    'windows.227f98c6268dbd3b': (None, RAW_LABELS),
    'windows.99d158fdd59c9dcf': (None, RAW_LABELS),
    'windows.1de64af71556fd46': (None, RAW_LABELS),
    'windows.28c1ddbf4b6316e4': (None, RAW_LABELS),
    'windows.408d7ecc4e0a4231': (None, RAW_LABELS),
    'windows.3336fef5ce22df66': (None, RAW_LABELS),
    'windows.530f71b023bac5c5': (None, RAW_LABELS),
    'windows.f635b875351ae484': (None, RAW_LABELS),
    'windows.740bca53ad424a02': (None, RAW_LABELS),
    'windows.8183f0272ad775b9': (None, RAW_LABELS),
    'windows.a2ce55a371665d20': (None, RAW_LABELS),
    'windows.e9102b9b50352aad': (None, RAW_LABELS),
    'windows.f69bc8602fbe13ca': (None, RAW_LABELS),
    'windows.3485f5f04d4517e9': (None, RAW_LABELS),
    'windows.0bec4fb74cb2a65a': (None, RAW_LABELS),
    'windows.177ff091dcee9c8d': (None, RAW_LABELS),
    'windows.25ac47d176b5aaa7': (None, RAW_LABELS),
    'windows.fdc66443254012ec': (None, RAW_LABELS),
    'windows.3ace9a32873e249e': (None, RAW_LABELS),
    'windows.e0cd1103f0b6bb41': (None, RAW_LABELS),
    'windows.b048256362718da0': (None, RAW_LABELS),
    'windows.b294e4f6418de80b': (None, RAW_LABELS),
    'windows.804fcde3694bf6f8': (None, RAW_LABELS),
    'windows.23108c069ccef14f': ('Snipping Tool notice', {}),
    'windows.7624ffa91ac7eb6d': ('Power saving: ultra low power mode', {}),
    'windows.620784a60cb8b67d': ('Application telemetry (policy)', {}),
    'windows.bdc41efe78544606': ('Automatic update downloads (this user)', {}),
    'windows.6e004d12fb8fbf31': ('Local computer discovery (policy)', {}),
    'windows.2569c61643c6be82': ('Windows error reporting (policy)', {}),
}
TITLE_NAMES = {
    'windows.67abb85af8c72539': 'getting updates from other PCs (SystemSettingsDownloadMode)',
    'windows.6d5218c2f3c4b252': 'automatic driver updates (policy)',
    'windows.a42338997dc856a9': 'automatic driver updates (SearchOrderConfig)',
    'windows.faaeee4eb9a3c4a0': 'the energy saver state (EnergySaverState)',
    'windows.4eea42c34823699b': 'energy recommendations (EnergyRecommendations)',
    'windows.70e9af4619936877': 'delaying Windows upgrades (older policy)',
    'windows.583497ca75548150': 'the delay for Windows upgrades (older policy)',
    'windows.ddf593f5b0b79658': 'the minimum frame rate for display overlays',
    'windows.85d652fd4834d729': 'the mouse timer coalescing value (RITdemonTimerPowerSaveCoalescing)',
    'windows.5def080487a3a583': 'the mouse timer power saving delay (RITdemonTimerPowerSaveElapse)',
    'windows.f736ec652cbeba77': 'the mouse update interval for background apps (RawMouseThrottleDuration)',
    'windows.b9588d8d21303ffe': 'the leeway for that mouse update interval (RawMouseThrottleLeeway)',
    'windows.9f626a72aa00c77a': 'feedback questions from Windows',
    'windows.ace5da5cbef46267': 'the time between feedback questions',
    'windows.11f19fdb926f9d81': 'the restore point interval while you use the PC',
    'windows.ad6fb424404e94c0': 'online speech recognition (this user)',
    'windows.2cc6f805d9290289': 'the older startup log for diagnostic data (AutoLogger-Diagtrack-Listener)',
    'windows.4465a16836885dd9': 'the startup log for diagnostic data (Diagtrack-Listener)',
    'windows.3ea6b90b43ac0657': 'recently opened files in Start and File Explorer',
    'windows.0b49273b328b977a': 'Sleep in the power menu',
    'windows.4bb03ab1a2d9e3f2': 'Hibernate in the power menu',
    'windows.a550d8f52be3bc63': 'waking the PC to install updates',
    'windows.47547b7aa50a1068': 'restart notifications from Windows Update',
    'windows.227d16767c511a3f': 'the Windows Update icon in the taskbar',
    'windows.959d3b09b1fa7945': 'notices when an app asks for your location',
    'windows.f1a56afdb6eea613': 'timer requests that count for the whole PC',
    'windows.2fad674f85267c09': 'Windows game recording (Game DVR)',
    'windows.6915144d3bff380d': 'recording games and apps (App capture)',
    'windows.f70cb08b28f96d33': 'background game recording (Game DVR, this user)',
    'windows.4e6bfb30b8dfb004': 'peeking at the desktop',
    'windows.77b147e14f1dabc7': 'the see-through selection box in File Explorer',
    'windows.759094d42700331c': 'taskbar animations',
    'windows.7f840ab65f2480ca': 'saving taskbar thumbnail previews',
    'windows.3ace9a32873e249e': 'shadows behind desktop icon names',
    'windows.8af0b4fc90a8f16a': 'animations when windows are minimized or maximized',
    'windows.25ac47d176b5aaa7': 'the default for the shadow under the mouse pointer',
    'windows.415e5f2812d356e8': 'the default for animations inside windows',
    'windows.73c0b56497d5ff67': 'the default for fading menu items',
    'windows.7dfb60938b3f8d59': 'the default for tooltip animations',
    'windows.848ea9516f57bcaa': 'the default for peeking at the desktop',
    'windows.8e461c826e188da2': 'the default for menu animations',
    'windows.9f2a4b261c5e4738': 'the default for saving taskbar thumbnail previews',
    'windows.b76e23a133f51587': 'the default for sliding list boxes open',
    'windows.c761d5bf4014a520': 'the default for animations when windows are minimized or maximized',
    'windows.db6e67a5039ae167': 'the default for the see-through selection box',
    'windows.edcd8bebaad068e7': 'the default for taskbar animations',
    'windows.f775a7ba4180e003': 'the default for smooth scrolling lists',
    'windows.fdc66443254012ec': 'the default for shadows under windows',
    'windows.d98a72c5f18faf64': 'the desktop shortcut when Edge is installed',
    'windows.3e2ef460aed7f8bd': 'the automatic move to the new Outlook',
    'windows.46da89b548fb96f6': 'the automatic move to the new Outlook (user setting)',
    'windows.c5a3463ac3fe7bce': 'the consent for online typing and speech personalization',
    'windows.90d6e61ebdfaf38b': 'learning from your contacts',
    'windows.2a0ca22e7943f7cd': 'letting the app in front control your lights',
    'windows.4bcc4643e31ed24e': 'matching your lights to the Windows accent color',
    'windows.df796a6bd69f00d9': 'Dynamic Lighting',
    'windows.ecde31c4d826f41e': 'Dynamic Lighting',
    'windows.88eaa4f9f6eaf65c': 'Home in File Explorer',
    'windows.f18928d6bc25be49': 'Gallery in File Explorer',
    'windows.06a9c4e83ddd7585': 'finding nearby PCs by name (LLMNR)',
    'windows.bcf993da8ddf0da3': 'the dimmed screen behind administrator prompts',
    'windows.0765f2bafa20be4c': 'the Recall feature',
    'windows.a773a727307cc063': 'automatic updates of offline maps',
    'windows.87e3c0d51161c726': 'the Leo AI chat in Brave',
    'windows.a62306ccd179d306': 'usage statistics from Brave (P3A)',
    'windows.d9e44f6da0aa2abf': 'the usage ping from Brave',
    'windows.5d3b11f8a7c0b4de': 'usage and crash reports from Brave',
    'windows.4b3cbe4de1386404': 'extra Safe Browsing reports from Brave',
    'windows.533e90897d348df0': 'reports about the pages you visit from Brave',
    'windows.917b760569e4c0c5': 'features Edge downloads in the background',
    'windows.6479c1a3fd46255d': 'Collections in Edge',
    'windows.3b1c22af4ac2bf82': 'Edge Insider promotions',
    'windows.0c389a8455d307ab': 'donation suggestions in Edge',
    'windows.16d7e93acb51a80d': 'one Edge extension (ofefcgjbeghpigppfmkologfjadafddi)',
    'windows.665b3c1700d0d9f2': 'the AI components page in Settings',
    'windows.c3ff4641d275bd79': 'usage data from PowerShell',
    'windows.e0cd1103f0b6bb41': 'the Chat icon in the taskbar (TaskbarMn)',
    'windows.b048256362718da0': 'the wait before a held key repeats',
    'windows.0bec4fb74cb2a65a': 'thumbnails instead of icons',
    'windows.f83fa56ccd83bc69': 'window contents while dragging',
    'windows.d0d508fd6190fb3f': 'font smoothing',
    'windows.a587442ede22c7bd': 'the kind of font smoothing',
    'windows.3d8a7ac1606c89b0': 'the visual effects choice in Windows',
    'windows.e8d47a9189180b1e': 'combining taskbar buttons on other displays',
    'windows.a3ef1b9be546a49a': 'combining taskbar buttons',
    'windows.e0e33ada9b3951f7': 'what File Explorer opens to',
    'windows.b3ed2a21f895b89b': 'the display overlay test mode',
    'windows.079018f691b27542': 'the first mouse acceleration threshold',
    'windows.ced5e140ccf6e55d': 'the second mouse acceleration threshold',
    'windows.09240c8c2144ffde': 'Num Lock on the sign-in screen',
    'windows.791468133ef9ae2a': 'Num Lock after you sign in',
    'windows.692663b76fcc7c15': 'the time a graphics driver gets to finish',
    'windows.f5c43d5a93e63c26': 'the time the graphics card gets to respond',
    'windows.de0e39e04f73dbfa': 'hardware-accelerated GPU scheduling',
    'windows.653ccb5ad8a90725': 'app access to generative AI (policy)',
    'windows.d9059312ddd8f108': 'syncing all Windows settings',
    'windows.f869659084b9cfa8': 'file samples to Microsoft (Defender policy)',
    'windows.5d7add5cbb495d27': 'SmartScreen web checks for Microsoft Store apps',
    'windows.8b55b8d9de3ee04e': 'Brave VPN',
    'windows.a5176e23e48cf55f': 'Tor in Brave',
    'windows.7c879da8cd8b0870': 'Windows Error Reporting for everyone on this PC',
    'windows.59cff5b16fd42835': 'Click to Do',
    'windows.389efb50bc4b96f7': 'the lock screen',
    'windows.ef71ce44f921c073': 'the password reveal button',
    'windows.ed2018dc997830ac': 'the Settings agent',
    'windows.76660aa4f3c01856': 'the Office first-run movie',
    'windows.8a38fb053db5c069': 'the Windows Spotlight icon on the desktop',
    'windows.508bbe88d85212c0': 'the Recommended section in Start (device management)',
    'windows.554e95a2edd62fbc': 'the Recommended section in Start',
    'windows.452a78b8ea406897': 'the Hibernate option in the power menu',
    'windows.e07ab726e81b26fd': 'the lock screen camera',
    'windows.239439d2ee35c20d': 'the Windows location provider',
    'windows.75800f3d9de3671e': 'Automatic Maintenance',
    'windows.22bf56124768d4a0': 'the VBS security hardware requirement',
    'windows.f621c6877f2af1d1': 'the Windows hypervisor',
    'windows.f5bf7a12d3552d6f': 'the Spectre and Meltdown override',
    'windows.6eec44b714e4d017': 'Control Flow Guard',
    'windows.1d01b65657d5e690': 'the Memory Integrity policy',
    'windows.ae43ec1ad4d18806': 'the virtualization-based security (VBS) policy',
    'windows.fc77ad1ae7fd45fa': 'the Credential Guard policy',
    'windows.b10f431287eb9ff8': 'the Credential Guard LSA policy',
    'windows.3d74ed5a692c3882': 'the VBS security hardware policy',
    'windows.a16e4b9ad8756998': 'Multi-Plane Overlay (MPO)',
    'windows.6e004d12fb8fbf31': 'finding nearby PCs by name',
    'windows.88fe51b11c7ae2aa': 'Wi-Fi sharing (Wi-Fi Sense)',
    'windows.bdc41efe78544606': 'automatic update downloads (this user)',
    'windows.e9532baa5070c199': 'restarts while signed in (this user)',
    'windows.373d0bc9505f99f5': 'the Sleep option in the power menu',
    'windows.3e8ff04043ea07d7': 'the list of apps always allowed to use location',
    'windows.e3deaa46306542cb': 'the list of apps never allowed to use location',
    'windows.83e3708115254202': 'the list of apps you choose location access for',
    'windows.4f4a7db22a77ee0d': 'Storage Sense',
    'windows.be67257ae643130f': 'app access to your calendar',
    'windows.1d1c29f00646cf6d': 'app access to your call history',
    'windows.e0b7a561e07c8967': 'app access to your contacts',
    'windows.f141a691cb4d08a1': 'app access to your email',
    'windows.2569c61643c6be82': 'Windows error reporting',
    'Download processing': 'download processing on the network adapter',
    'Site information sent to Microsoft': 'sending site information to Microsoft',
    'Browsing data for personalization': 'personalization from browsing data',
    'Personalized tips from diagnostic data': 'personalized tips from diagnostic data',
    'Activity publishing': 'publishing your activity history',
    'Activity uploads': 'uploading your activity history',
    'Advertising ID': 'the advertising ID',
    'App diagnostic access': 'app access to details about other apps',
    'New Outlook switch': 'the New Outlook switch',
    'Screen capture without border': 'screen capture without a border',
    'Search Companion content updates': 'Search Companion content updates',
    'Automatic restart while signed in': "automatic restarts while you're signed in",
    'Automatic update policy': 'automatic Windows updates',
    'Crash screen emoticon': 'the sad face on crash screens',
    'Crash screen technical details': 'technical details on crash screens',
    'Notification Center': 'Notification Center',
    'Toast notifications': 'pop-up notifications',
    'Messenger improvement program': 'the Windows Messenger improvement program',
    'Internet Explorer improvement program': 'the Internet Explorer improvement program',
    'Windows improvement program': 'the Windows improvement program',
}
TITLES = {
    'windows.583497ca75548150': {'On (1)': 'Delay Windows upgrades by 1 month (older policy)', '1': 'Delay Windows upgrades by 1 month (older policy)'},
    'windows.0b49273b328b977a': {'On (1)': 'Show Sleep in the power menu', 'Off (0)': 'Hide Sleep in the power menu'},
    'windows.4bb03ab1a2d9e3f2': {'On (1)': 'Show Hibernate in the power menu', 'Off (0)': 'Hide Hibernate in the power menu'},
    'windows.227d16767c511a3f': {'Off (0)': 'Hide the Windows Update icon in the taskbar'},
    'windows.88eaa4f9f6eaf65c': {'Off (0)': 'Hide Home in File Explorer'},
    'windows.f18928d6bc25be49': {'Off (0)': 'Hide Gallery in File Explorer'},
    'windows.3ace9a32873e249e': {'1': 'Turn on shadows behind desktop icon names', '0': 'Turn off shadows behind desktop icon names'},
    'windows.8af0b4fc90a8f16a': {'1': 'Turn on animations when windows are minimized or maximized', '0': 'Turn off animations when windows are minimized or maximized'},
    'windows.f83fa56ccd83bc69': {'1': 'Show window contents while dragging', '0': 'Hide window contents while dragging'},
    'windows.0bec4fb74cb2a65a': {'0': 'Show thumbnails instead of icons'},
    'windows.d0d508fd6190fb3f': {'2': 'Turn on font smoothing'},
    'windows.a587442ede22c7bd': {'Font Smoothing Type: 2': 'Use ClearType for font smoothing'},
    'windows.3d8a7ac1606c89b0': {'Visual FXSetting: 1': 'Set the visual effects choice in Windows to best appearance', 'Visual FXSetting: 3': 'Set the visual effects choice in Windows to custom'},
    'windows.e8d47a9189180b1e': {'MMTaskbar Glom Level: 0': 'Always combine taskbar buttons on other displays', 'MMTaskbar Glom Level: 2': 'Never combine taskbar buttons on other displays'},
    'windows.a3ef1b9be546a49a': {'Taskbar Glom Level: 0': 'Always combine taskbar buttons', 'Taskbar Glom Level: 2': 'Never combine taskbar buttons'},
    'windows.e0e33ada9b3951f7': {'Launch To: 1': 'Open File Explorer to This PC', 'Launch To: 2': 'Open File Explorer to Home'},
    'windows.b3ed2a21f895b89b': {'Overlay Test Mode: 5': 'Set the display overlay test mode to 5'},
    'windows.8770c13a482bd972': {'Warn': 'Warn before running unrecognized apps (SmartScreen)'},
    'windows.665b3c1700d0d9f2': {'hide:aicomponents': 'Hide the AI components page in Settings'},
    'windows.079018f691b27542': {'Mouse Threshold1: 6': 'Set the first mouse acceleration threshold to 6', 'Mouse Threshold1: 0': 'Set the first mouse acceleration threshold to 0'},
    'windows.ced5e140ccf6e55d': {'Mouse Threshold2: 10': 'Set the second mouse acceleration threshold to 10', 'Mouse Threshold2: 0': 'Set the second mouse acceleration threshold to 0'},
    'windows.09240c8c2144ffde': {'2': 'Turn on Num Lock on the sign-in screen', '0': 'Turn off Num Lock on the sign-in screen'},
    'windows.791468133ef9ae2a': {'2': 'Turn on Num Lock after you sign in', '0': 'Turn off Num Lock after you sign in'},
    'windows.692663b76fcc7c15': {'Tdr Ddi Delay: 10': 'Give a graphics driver 10 seconds to finish'},
    'windows.f5c43d5a93e63c26': {'Tdr Delay: 10': 'Give the graphics card 10 seconds to respond'},
    'windows.de0e39e04f73dbfa': {'Hw Sch Mode: 2': 'Turn on hardware-accelerated GPU scheduling', 'Hw Sch Mode: 1': 'Turn off hardware-accelerated GPU scheduling'},
    'windows.653ccb5ad8a90725': {'Let Apps Access Generative AI: 2': 'Block app access to generative AI (policy)'},
    'windows.d9059312ddd8f108': {'Sync Policy: 5': 'Turn off syncing all Windows settings'},
    'windows.f869659084b9cfa8': {'Submit Samples Consent: 2': 'Send no file samples to Microsoft (Defender policy)'},
    'windows.16d7e93acb51a80d': {'ofefcgjbeghpigppfmkologfjadafddi': 'Block one Edge extension (ofefcgjbeghpigppfmkologfjadafddi)'},
    'windows.c3ff4641d275bd79': {'1': 'Turn off usage data from PowerShell'},
    'windows.b048256362718da0': {'0': 'Set the wait before a held key repeats to the shortest', '1': 'Set the wait before a held key repeats to the second shortest'},
    'windows.0765f2bafa20be4c': {'Disabled': 'Turn off the Recall feature'},
    'windows.eebc9f3fde48834c': {'On': 'Put program memory at random spots (exploit protection)', 'Off': 'Stop putting program memory at random spots (exploit protection)'},
    'windows.05719d3bbe469a81': {'On': 'Keep programs from running code hidden in data (exploit protection)'},
    'windows.feed5b43081ccd87': {'On': 'Use a wider range of random memory spots for 64-bit programs (exploit protection)', 'Off': 'Stop using a wider range of random memory spots for 64-bit programs (exploit protection)'},
    'windows.ff7c1955e9c48cfa': {'On': "Check a program's error handling before it runs (exploit protection)", 'Off': "Stop checking a program's error handling before it runs (exploit protection)"},
    'windows.28146ee0c1c01a41': {'Off': 'Stop closing programs that misuse system handles (exploit protection)'},
    'windows.425c7c122debad41': {'Off': 'Stop blocking old-style add-ins in programs (exploit protection)'},
    'windows.4e370476ec7da1d5': {'Off': 'Stop moving every program to a new memory spot (exploit protection)'},
    'windows.4f67b523391fa90d': {'Off': 'Stop logging fonts from outside the Windows font folder (exploit protection)'},
    'windows.503faa10463becc1': {'Off': 'Stop logging code that programs create while they run (exploit protection)'},
    'windows.8888baaf939cd57c': {'Off': 'Stop logging program files loaded from network shares (exploit protection)'},
    'windows.ce1a1856ab034ce4': {'Off': 'Stop making exceptions for older programs that run code from data (exploit protection)'},
    'windows.edfcc4d1ab758ab8': {'Off': 'Stop blocking jumps into shared functions a program never asked for (exploit protection)'},
    'windows.f906140db3b12805': {'Off': 'Stop blocking code that programs create while they run (exploit protection)'},
    'windows.fb2a5a0a4f1642de': {'Off': 'Stop blocking program files loaded from network shares (exploit protection)'},
    'windows.553b5f6e978fe382': {'Off (1)': 'Keep the Windows kernel and drivers in memory', 'On (0)': 'Let Windows move its kernel and drivers to disk'},
    'windows.d2bfe18a6b3f5d99': {'Limited (1)': 'Limit crash dump collection'},
    'windows.d09ccd0fee309f49': {'Off for this user': 'Turn off Windows tips for this user'},
    'windows.50bd3b2d47c9e7b3': {'On (1)': 'Send Do Not Track requests in the old Microsoft Edge'},
    'windows.4507a73b6ce058e6': {'Cleared (0)': 'Clear the Memory Integrity owner record', 'Was Enabled By: 2': 'Set the Memory Integrity owner record to 2'},
    'windows.1a312f189b5815d5': {'On (1)': 'Opt Hyper-V out of VBS'},
    'windows.f621c6877f2af1d1': {'Automatic': 'Start the Windows hypervisor with Windows'},
    '0.5 ms timer request': {'Start request': 'Request a 0.5 ms timer', 'Stop request': 'Stop the 0.5 ms timer request'},
    'Start timer at Windows sign-in': {'Enabled': 'Start timer at Windows sign-in', 'Disabled': 'Stop starting the timer at Windows sign-in'},
    'Do Not Track requests': {'Send requests': 'Send Do Not Track requests'},
    'Websites checking saved payment methods': {'Off': 'Stop websites checking for saved payment methods'},
    'File Explorer sync-provider suggestions': {'Hide': 'Hide sync provider suggestions in File Explorer', 'Show': 'Show sync provider suggestions in File Explorer'},
    'Recall availability': {'Remove Recall and its snapshots': 'Remove Recall and its snapshots'},
    'Recall snapshots': {'Off and delete saved snapshots': 'Turn off Recall snapshots and delete saved ones'},
    'Edge encrypted DNS': {'Allow unencrypted fallback': 'Use encrypted DNS in Edge when available', 'Encrypted lookups only': 'Use only encrypted DNS in Edge'},
    'Microsoft service address blocklist': {'Block listed addresses': 'Block Microsoft service addresses'},
    'Telemetry address blocklist': {'Block listed addresses': 'Block telemetry addresses'},
    'Update address blocklist': {'Block listed addresses': 'Block Windows Update addresses'},
    'Network usage tracking': {'Automatic': 'Turn on network usage tracking'},
    'Share update downloads': {'Direct downloads only': 'Download updates directly, not from other PCs', 'Share across the internet': 'Share update downloads across the internet'},
    'Advertising ID': {'User chooses': 'Let each user choose about the advertising ID'},
    'Device name in diagnostic data': {'Exclude': "Leave this PC's name out of diagnostic data"},
    'Let Windows apps access presence sensing': {'Force Deny': 'Block apps from using presence sensing'},
    'Let Windows apps make use of Text and image generation features of Windows': {'Force Deny': 'Block apps from using Windows text and image generation'},
    'Office diagnostic data': {'No diagnostic data': 'Send no Office diagnostic data'},
    'Office personal information sharing': {'Blocked — legacy Office': 'Block personal information sharing in older Office versions'},
    'Outlook version': {'New': 'Use the new Outlook', 'Classic': 'Use classic Outlook'},
    'Share language preferences with websites': {'Block': 'Stop sharing language preferences with websites', 'Allow': 'Share language preferences with websites'},
    'Windows diagnostic data': {'Off — supported editions only': 'Turn off Windows diagnostic data', 'Required diagnostic data': 'Send only required Windows diagnostic data'},
    'Legacy Defender disable policy': {'Legacy disable request': 'Turn off Microsoft Defender on older Windows versions'},
    'SmartScreen response': {'Warn': 'Warn before running unrecognized apps (SmartScreen)'},
    'Drivers from Windows Update': {'Exclude': 'Keep drivers out of Windows Update'},
    'Feature update deferral': {'Use deferral policy': 'Turn on the feature update delay'},
    'Feature update delay': {'365 days': 'Delay feature updates by 365 days'},
    'Update download and installation': {'Notify before downloading': 'Notify me before downloading updates'},
    'Update notifications': {'Hide all update notifications': 'Hide all update notifications'},
    'Use custom update notification policy': {'Yes': 'Use a custom update notification policy'},
    'Use optional-update policy': {'Yes': 'Let a policy control optional updates'},
    'Adobe network block list': {'Block listed hosts': 'Block Adobe network addresses', 'Remove this block list': 'Remove the Adobe network block'},
    'App theme': {'Dark': 'Use dark mode for apps', 'Light': 'Use light mode for apps'},
    'Windows theme': {'Dark': 'Use dark mode for Windows', 'Light': 'Use light mode for Windows'},
    'Hibernation': {'Full': 'Turn on full hibernation'},
    'Long file paths': {'Allow in compatible apps': 'Allow long file paths in compatible apps', 'Use legacy limit': 'Use the old file path length limit'},
    'NTFS last-access timestamps': {'Update timestamps': 'Update the last-opened time on files', 'Do not update timestamps': 'Stop updating the last-opened time on files'},
    'Scrollbars': {'Always show': 'Always show scrollbars', 'Hide when idle': 'Hide scrollbars when idle'},
    'Taskbar alignment': {'Left': 'Align the taskbar to the left', 'Center': 'Center the taskbar'},
    'Ultimate Performance power plan': {'Use Ultimate Performance': 'Use the Ultimate Performance power plan', 'Return to previous plan': 'Return to the previous power plan'},
}
SERVICE_TITLES = {
    'BTHMODEM': 'the Bluetooth modem driver', 'BluetoothUserService': 'the Bluetooth user service', 'BthA4dp': 'the Bluetooth audio driver', 'BthHFEnum': 'the Bluetooth hands-free driver',
    'BthLEEnum': 'the Bluetooth Low Energy driver', 'BthMini': 'the Bluetooth radio driver', 'HidBth': 'the Bluetooth mouse and keyboard driver', 'Microsoft_Bluetooth_AvrcpTransport': 'the Bluetooth media controls driver',
    'CscService': 'Offline Files', 'DcpSvc': 'the data collection service', 'DiagTrack': 'the Windows telemetry service', 'InventorySvc': 'the app compatibility inventory', 'MapsBroker': 'the downloaded maps service',
    'MessagingService': 'the text messaging service', 'NPSMSvc': 'the now playing service', 'NetBT': 'NetBIOS over TCP/IP', 'OneSyncSvc': 'mail, calendar and contacts sync', 'PcaSvc': 'the Program Compatibility Assistant',
    'PimIndexMaintenanceSvc': 'contact search indexing', 'PrintDeviceConfigurationService': 'the printer setup service', 'PrintNotify': 'printer notifications', 'PrintScanBrokerService': 'the print and scan broker',
    'Spooler': 'the printing service', 'printworkflowusersvc': 'the print workflow service', 'usbprint': 'the USB printer driver', 'SEMgrSvc': 'NFC payments', 'SharedAccess': 'Internet Connection Sharing',
    'StorSvc': 'the storage service', 'SysMain': 'app preloading (SysMain)', 'UnistoreSvc': 'contacts and calendar storage', 'UserDataSvc': 'app access to contacts and calendar data', 'WFDSConMgrSvc': 'the Wi-Fi Direct service',
    'WMPNetworkSvc': 'Windows Media Player sharing', 'WSAIFabricSvc': 'the Windows AI service', 'WSearch': 'Windows Search indexing', 'diagnosticshub.standardcollector.service': 'the diagnostics collector',
    'dmwappushservice': 'device management push messages', 'fhsvc': 'File History', 'icssvc': 'the mobile hotspot service', 'lfsvc': 'the location service', 'stisvc': 'the scanner and camera service',
    'wcncsvc': 'Wi-Fi Protected Setup', 'wisvc': 'the Windows Insider service', 'HvHost': 'the Hyper-V host service', 'Vid': 'the Hyper-V virtualization driver', 'hvcrash': 'the Hyper-V crash driver',
    'hvservice': 'the Hyper-V hypervisor driver', 'hyperkbd': 'the Hyper-V virtual keyboard', 'hypervideo': 'the Hyper-V virtual display', 'vmicguestinterface': 'Hyper-V guest file copy', 'vmicheartbeat': 'the Hyper-V guest heartbeat',
    'vmickvpexchange': 'Hyper-V guest data exchange', 'vmicrdv': 'the Hyper-V remote desktop service', 'vmicshutdown': 'Hyper-V guest shutdown', 'vmictimesync': 'Hyper-V guest time sync',
    'vmicvmsession': 'Hyper-V PowerShell sessions', 'vmicvss': 'Hyper-V guest backup',
}
TASK_TITLES = {
    'AitAgent': 'the app usage data task', 'BthSQM': 'the Bluetooth usage data task', 'Consolidator': 'the customer experience data task', 'Device': 'the device information task', 'GatherNetworkInfo': 'the network information task',
    'KernelCeipTask': 'the Windows kernel usage data task', 'Microsoft Compatibility Appraiser': 'the Windows upgrade compatibility check', 'Microsoft-Windows-DiskDiagnosticDataCollector': 'the disk diagnostic data task',
    'ProgramDataUpdater': 'the app compatibility data task', 'Proxy': 'the disk check usage data task', 'Scheduled Start': 'the Windows Update scheduled start', 'ScheduledDefrag': 'scheduled drive optimization',
    'Sqm-Tasks': 'the security chip usage data task', 'UsbCeip': 'the USB usage data task',
}
SECTIONS = {'Privacy': 'privacy', 'Apps and browsers': 'apps', 'Services': 'services', 'Devices': 'devices', 'Network': 'network', 'Desktop and File Explorer': 'windows', 'Windows & Explorer': 'windows', 'Windows Update': 'updates', 'Scheduled tasks': 'services', 'Security': 'security', 'Gaming and display': 'gaming', 'System': 'windows'}
NETWORK_SUMMARIES = {
    ('value', 'NetworkThrottlingIndex'): 'Balance network traffic with games and media.',
    ('value', 'FastSendDatagramThreshold'): 'Connection behavior for frequent app updates.',
    ('value', 'NonBestEffortLimit'): 'Control app bandwidth reservations.',
    ('value', '*EEE'): 'Lower power use can affect connection response.',
    ('value', '*InterruptModeration'): 'Trade off connection delay and CPU use.',
    ('value', 'DisableTaskOffload'): 'Can affect CPU use and throughput.',
    ('value', 'TCPNoDelay'): 'Response behavior for small TCP transfers.',
    ('value', 'TcpAckFrequency'): 'Response timing for latency-sensitive TCP apps.',
    ('value', 'NetbiosOptions'): 'Disabling can affect older local networks.',
    ('value', 'EnableMulticast'): 'Some local sharing setups need name discovery.',
    ('value', 'DisabledComponents'): 'Disabling IPv6 can affect apps and connectivity.',
    ('value', 'NoActiveProbe'): 'Some sign-in pages rely on these internet checks.',
    ('value', 'AutoConnectAllowedOEM'): 'Legacy Wi-Fi preference; may have no effect.',
    ('value', 'FeatureStates'): 'Legacy sharing features absent in current Windows.',
    ('value', 'DODownloadMode'): 'Sharing updates uses upload bandwidth.',
    ('value', 'DnsOverHttpsMode'): 'Protect website lookups in Microsoft Edge.',
    ('value', 'NameServer'): 'Choose DNS lookup and content-filtering services.',
    ('value', 'DohFlags'): 'Prefer encryption for the selected DNS provider.',
    ('network-adapter', 'lso'): 'Upload handling depends on adapter support.',
    ('network-adapter', 'rsc'): 'Balance download throughput and CPU use.',
    ('network-adapter', 'ipv6-binding'): 'Turning off can interrupt apps that need IPv6.',
    ('teredo', 'type'): 'Some multiplayer and party features need this.',
    ('service', 'Ndu'): 'Disabling tracking removes network usage totals.',
    ('dns-over-https', 'configuration'): 'Enable encrypted DNS; select the provider separately.',
    ('firewall-profile', 'enabled'): 'Turning this off reduces network protection.',
    ('firewall-blocklist', 'rule'): '2022 blocklist; may interrupt Microsoft services.',
}


def compile_presentation():
    catalog = json.loads((ROOT / 'backend/catalogs/windows-tweaks.json').read_text())
    coverage = json.loads((ROOT / 'backend/catalogs/windows-tweak-coverage.json').read_text())
    gaming = {row['id']: row['category'] for row in json.loads((ROOT / 'backend/catalogs/sources/gaming.json').read_text())['records']}
    source_sections = {}
    dns_choices = {}
    provider_members = {}
    for record in coverage['records']:
        category = gaming.get(record['sourceId']) if record['product'] == 'Gaming toggles' else None
        section = {'Network': 'network', 'CPU & Scheduling': 'gaming', 'GPU & Display': 'gaming', 'Input': 'devices', 'Security': 'security'}.get(category)
        for option in record['options']:
            for selection in option['selections']:
                if section:
                    source_sections[selection['settingId']] = section
                if record['product'] == 'Chris Titus Tech WinUtil' and record['sourceId'] == 'WPFchangedns':
                    provider = option['id'].replace('_', ' ').replace('Open DNS', 'OpenDNS')
                    dns_choices[(selection['settingId'], selection['optionId'])] = 'Automatic (network default)' if provider == 'DHCP' else provider
                    provider_members.setdefault(selection['settingId'], set()).add(provider)
    result = {}
    for setting in catalog['settings']:
        section = source_sections.get(setting['id'], SECTIONS.get(setting['category'], 'windows'))
        first = setting['options'][0]
        change = (first['changes'] or first.get('controls', []))[0]
        address = change['address']
        value_name = address.get('valueName', '')
        kind, prop = address.get('kind'), address.get('property')
        entry = {'section': section}
        if kind in ('download-blocker', 'windows-features'):
            entry['section'] = 'debloat'
        if kind == 'mitigations':
            entry['section'] = 'security'
        if 'office' in address.get('keyPath', '').lower() or any(word in setting['name'].lower() for word in ('diagnostic data', 'browsing history', 'telemetry', 'personal information')):
            entry['section'] = 'privacy'
        extras = setting['category'] in ('Apps and browsers', 'System', 'Desktop and File Explorer', 'Windows & Explorer') and any(word in setting['name'].lower() for word in ('advertis', 'sponsored', 'suggestion', 'recommendation', 'subscription button', 'ai-generated themes', 'bing chat', 'sidebar', 'shopping assistant', 'copilot', 'cortana'))
        if extras or 'contentdeliverymanager' in address.get('keyPath', '').lower() or 'copilot' in value_name.lower() or value_name in ('AllowNewsAndInterests', 'EnableFeeds', 'TaskbarDa', 'AllowCortana', 'AllowRecallEnablement', 'DisableAIDataAnalysis', 'DisableWindowsConsumerFeatures', 'DisableConsumerFeatures', 'SilentInstalledAppsEnabled'):
            entry['section'] = 'debloat'
        field = prop if kind == 'defender' else next((key for key in change['value'] if '.Override' not in key), None) if kind == 'mitigations' else None
        if (kind, field) in SECURITY:
            entry['name'], entry['description'] = SECURITY[(kind, field)]
            if kind == 'mitigations':
                entry['choices'] = {option['id']: {'ON': 'On', 'OFF': 'Off'}[option['controls'][0]['value'][field]] for option in setting['options']}
        copy = NETWORK.get(value_name)
        if copy:
            name, description, topic, labels = copy
            entry.update(section='network', name=name, description=description, topic=topic, choices={})
            for option in setting['options']:
                assignment = option['changes'][0]
                value = assignment.get('dword')
                if assignment.get('value', {}).get('type') in (1, 2):
                    value = base64.b64decode(assignment['value']['bytes']).decode('utf-16le').rstrip('\0')
                elif assignment.get('value', {}).get('type') == 4:
                    value = str(int.from_bytes(base64.b64decode(assignment['value']['bytes']), 'little'))
                entry['choices'][option['id']] = labels.get(value, 'Remove this preference' if value is None and not assignment.get('bits') else 'Use this preference')
        if (kind, prop) in NATIVE_NETWORK:
            name, description, topic = NATIVE_NETWORK[(kind, prop)]
            entry.update(section='network', name=name, description=description, topic=topic, choices={})
            for option in setting['options']:
                value = option['controls'][0]['value']
                enabled = all(value.values()) if isinstance(value, dict) else value
                entry['choices'][option['id']] = ('Disabled' if value == 'Disabled' else 'Windows default') if kind == 'teredo' else 'Enabled' if enabled else 'Disabled'
        if kind == 'service' and address['target'] == 'Ndu':
            entry.update(section='network', name='Network usage tracking', description='Show data usage totals for your connections. Disabling tracking removes those totals.', topic='Connection')
        if value_name == 'NameServer':
            family = 'IPv6' if 'tcpip6' in address['keyPath'].lower() else 'IPv4'
            entry.update(section='network', name='DNS provider · ' + family, description='Choose the service used to find websites. Some providers also filter ads or unwanted content.', topic='DNS', choices={o['id']: dns_choices[(setting['id'], o['id'])] for o in setting['options']})
        if kind == 'dns-over-https' or value_name == 'DohFlags':
            members = provider_members.get(setting['id'], set())
            provider = next(iter(members)) if len(members) == 1 else 'Mullvad shared' if members and all(p.startswith('Mullvad') for p in members) else 'Shared provider'
            suffix = 'encrypted lookups' if kind == 'dns-over-https' else 'encrypted DNS preference'
            entry.update(section='network', name=provider + ' · ' + suffix, description=('Make encrypted lookups available for this provider. Select the provider separately to use it.' if kind == 'dns-over-https' else 'Prefer encrypted lookups when this provider is selected on the active connection.'), topic='DNS', choices={o['id']: 'Use this preference' for o in setting['options']})
        if kind == 'firewall-profile':
            name = {'Domain': 'Work network firewall', 'Private': 'Trusted network firewall', 'Public': 'Public network firewall'}[address['target']]
            entry.update(section='network', name=name, description='Protect this type of connection. Turning the firewall off reduces its protection; organization rules may take precedence.', topic='Firewall')
        if kind == 'firewall-blocklist':
            entry.update(section='network', description='Block a saved list of connections. The list is dated 2022 and may interrupt Microsoft services; it does not cover every current address.', topic='Firewall')
        defaults = {item['address']['valueName']: WINDOWS_DEFAULTS[(item['address']['keyPath'], item['address']['valueName'])] for option in setting['options'] for item in option['changes']
                    if (item['address'].get('keyPath'), item['address'].get('valueName')) in WINDOWS_DEFAULTS}
        if defaults:
            entry['defaults'] = defaults
        if kind == 'dns-over-https' and address['target'] in BUILT_IN_DOH:
            entry['defaults'] = {prop: dict(change['value'], autoUpgrade=False)}
        plain = SOURCE_GROUP.sub('', setting['name']).replace('Deny app access', 'App access')
        if plain != setting['name']:
            entry.setdefault('name', plain)
        if setting['id'] in PLAIN_NAMES:
            name, labels = PLAIN_NAMES[setting['id']]
            if name:
                entry['name'] = name
            if labels:
                entry['choices'] = {option['id']: labels[option['name']] for option in setting['options'] if option['name'] in labels}
        if entry['section'] == 'network' and not entry.get('description'):
            raise ValueError('Missing network description: ' + setting['id'])
        if entry['section'] == 'network':
            summary_key = (kind, value_name if kind == 'value' else address.get('target') if kind == 'service' else prop)
            entry['summary'] = NETWORK_SUMMARIES[summary_key]
        if setting['id'] in setting_texts.NAMES:
            entry['name'] = setting_texts.NAMES[setting['id']]
        titles(setting, entry, address)
        if not entry.get('description'):
            description = setting_texts.text(setting, address, entry.get('titleName'))
            if description:
                entry['description'] = description
        words = ' '.join((entry.get('description', ''), entry.get('summary', '')))
        if setting_texts.UNTESTED in setting['description'] and setting_texts.UNCHECKED_VALUE not in words:
            if setting_texts.OWN_TEST.search(words):
                raise ValueError('Text claims our own testing and also says it is not tested: ' + setting['id'])
            entry['untested'] = True
        result[setting['id']] = entry
    if len(result) != len(catalog['settings']):
        raise ValueError('Setting identity is not unique')
    distinguish(catalog, result)
    check_quotes(catalog, result)
    return result


def titles(setting, entry, address):
    name = entry.get('name') or setting['name']
    kind, target = address.get('kind'), address.get('target', '')
    noun = TITLE_NAMES.get(setting['id']) or TITLE_NAMES.get(name)
    if kind == 'service' and address['property'] in ('startup', 'running'):
        noun = SERVICE_TITLES.get(target, noun)
    if kind == 'scheduled-task':
        noun = TASK_TITLES.get(target.rsplit('\\', 1)[-1], noun)
    if noun:
        entry['titleName'] = noun
    phrases = TITLES.get(setting['id']) or TITLES.get(name)
    if phrases:
        labels = {option['id']: entry.get('choices', {}).get(option['id'], option['name']) for option in setting['options']}
        entry['titles'] = {identifier: phrases[label] for identifier, label in labels.items() if label in phrases}


def detail(setting, where):
    first = setting['options'][0]
    change = (first['changes'] or first.get('controls', []))[0]
    selector = change.get('selector') or {}
    value = change.get('value')
    if where.get('kind') == 'mitigations' and isinstance(value, dict):
        text = ', '.join(key.replace('.', ': ') for key in value if not key.split('.')[-1].startswith('Override'))
    elif selector.get('suffix'):
        text = selector['suffix'].rsplit('\\', 1)[-1]
    elif selector.get('filter'):
        text = {'primary-network-devices': 'active network adapters', 'network-devices': 'all network adapters', 'primary-interfaces': 'active connections'}.get(selector['filter'], selector['filter'].replace('-', ' '))
    elif any(option['changes'] and option['changes'][0].get('bits') for option in setting['options']):
        masks = sorted({option['changes'][0]['bits']['mask'] for option in setting['options'] if option['changes'] and option['changes'][0].get('bits')})
        text = 'flags ' + ', '.join(hex(mask) for mask in masks)
    elif first['changes'] and first['changes'][0].get('dword') is None and not first['changes'][0].get('value'):
        text = 'whole value'
    else:
        text = where.get('valueName') or where.get('target') or where.get('keyPath', '').rsplit('\\', 1)[-1]
    return re.sub(r'(?<=[a-z0-9])(?=[A-Z])', ' ', text).replace('_', ' ').strip() or 'default value'


def distinguish(catalog, result):
    settings = {setting['id']: setting for setting in catalog['settings']}
    def address(setting):
        first = setting['options'][0]
        return (first['changes'] or first.get('controls', []))[0]['address']
    def groups():
        names = {}
        for identifier, entry in result.items():
            names.setdefault((entry['section'], (entry.get('name') or settings[identifier]['name']).casefold()), []).append(identifier)
        return [members for members in names.values() if len(members) > 1]
    scopes = {'CurrentUser': 'this user', 'LocalMachine': 'all users'}
    for members in groups():
        if len({address(settings[identifier]).get('hive') for identifier in members}) > 1:
            for identifier in members:
                hive = address(settings[identifier]).get('hive')
                if hive in scopes:
                    entry, scope = result[identifier], ' (' + scopes[hive] + ')'
                    entry['name'] = (entry.get('name') or settings[identifier]['name']) + scope
                    if 'titleName' in entry:
                        entry['titleName'] += scope
                    if 'titles' in entry:
                        entry['titles'] = {option: title + scope for option, title in entry['titles'].items()}
    for members in groups():
        for identifier in members:
            result[identifier]['name'] = (result[identifier].get('name') or settings[identifier]['name']) + ' · ' + detail(settings[identifier], address(settings[identifier]))
    for members in groups():
        for identifier in members:
            where = address(settings[identifier])
            result[identifier]['name'] = (result[identifier].get('name') or settings[identifier]['name']) + ' · ' + (where.get('keyPath') or where.get('property') or identifier)
    if groups():
        raise ValueError('Setting names are not unique within a section')


QUOTES = re.compile(r'''"([^"]+)"|“([^”]+)”|(?<!\w)'(.+?)'(?!\w)|(?<!\w)‘(.+?)’(?!\w)''')


def check_quotes(catalog, result):
    names = {result[setting['id']].get('name') or setting['name'] for setting in catalog['settings']}
    menus = {option['name'] for setting in catalog['settings'] if setting['name'].endswith(': MUIVerb') for option in setting['options'] if option['changes'][0].get('value')}
    for setting in catalog['settings']:
        entry = result[setting['id']]
        choices = {entry.get('choices', {}).get(option['id'], option['name']) for option in setting['options']}
        hidden = choices & {'Remove this override', 'Not configured'}
        if hidden:
            choices = choices - hidden | {'Use Windows default'}
        words = ' '.join((entry.get('description', ''), entry.get('summary', '')))
        for match in QUOTES.finditer(words):
            quoted = next(filter(None, match.groups()))
            required = quoted in names and words[:match.start()].endswith(' with ') and words[match.end():].startswith(' on')
            if quoted not in choices | menus and not required:
                raise ValueError('Text names a choice that is not there: ' + setting['id'] + ' ' + quoted)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    text = json.dumps(compile_presentation(), indent=2, ensure_ascii=False) + '\n'
    if args.check:
        if OUTPUT.read_text() != text:
            raise SystemExit('Tweak presentation needs regeneration')
    else:
        OUTPUT.parent.mkdir(parents=True, exist_ok=True)
        OUTPUT.write_text(text)
    print('Tweak presentation covers every catalog setting.')


if __name__ == '__main__':
    main()
