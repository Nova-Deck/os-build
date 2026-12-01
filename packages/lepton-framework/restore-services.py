#!/usr/bin/env python3
# Re-enable the SystemServer services Lepton comments out that normal apps
# and Play services need: their managers use getServiceOrThrow, so
# getSystemService() returns null and apps crash.
#
#   restore-services.py SystemServer.smali [SDK]   edit in place (SDK defaults to 30)
#   restore-services.py --sdks                     the guest SDKs this can restore
#
# Android 11 (SDK 30): clipboard, restrictions, biometric + auth, NSD, cross-profile
# apps, hardware properties. Android 14 (SDK 34, Lepton 14) strips a different set
# (Valve's base-patches-34 0013): auth, cross-profile apps (Play services crash-loops
# without it), locale manager (per-app language) and people. Clipboard, restrictions
# and biometric run there, NSD left SystemServer, and HardwarePropertiesManagerService
# is no longer compiled into the jar at all.
import re
import sys

STARTED = {
    "30": ("Lcom/android/server/clipboard/ClipboardService;",
           "Lcom/android/server/restrictions/RestrictionsManagerService;",
           # BiometricService before AuthService, which binds to it at start
           # (stock Android 11 only starts it with fingerprint/face hardware).
           "Lcom/android/server/biometrics/BiometricService;",
           "Lcom/android/server/biometrics/AuthService;",
           "Lcom/android/server/pm/CrossProfileAppsService;"),
    # Android 14 starts BiometricService itself, earlier in startOtherServices.
    "34": ("Lcom/android/server/biometrics/AuthService;",
           "Lcom/android/server/pm/CrossProfileAppsService;",
           "Lcom/android/server/locales/LocaleManagerService;",
           "Lcom/android/server/people/PeopleService;"),
}
# Services Android 11 publishes by hand rather than through startService.
BY_HAND = {"30": ("nsd", "hwprops"), "34": ()}

if sys.argv[1:] == ["--sdks"]:
    print(" ".join(sorted(STARTED)))
    sys.exit(0)

p = sys.argv[1]
sdk = sys.argv[2] if len(sys.argv) > 2 else "30"
assert sdk in STARTED, f"no service list for SDK {sdk}"
s = open(p).read()
anchor = '    const-string v0, "AppServiceManager"\n'
assert s.count(anchor) == 1, "anchor"
SSM = "Lcom/android/server/SystemServer;->mSystemServiceManager:Lcom/android/server/SystemServiceManager;"
# The register holding `this` at the anchor: the one the next mSystemServiceManager load reads
# (v2 in Android 11's startOtherServices, v14 in Android 14's). v0 and v1 are scratch there.
m = re.compile(r"    iget-object v0, (v\d+), " + re.escape(SSM) + "\n").search(s, s.index(anchor))
assert m, "no mSystemServiceManager load after the anchor"
this = m.group(1)
START = "Lcom/android/server/SystemServiceManager;->startService(Ljava/lang/Class;)Lcom/android/server/SystemService;"
block = "    # novadeck: restored services\n"
for cls in STARTED[sdk]:
    block += f"""    :novadeck_try_{cls.split('/')[-1][:-1]}_start
    iget-object v0, {this}, {SSM}
    const-class v1, {cls}
    invoke-virtual {{v0, v1}}, {START}
    :novadeck_try_{cls.split('/')[-1][:-1]}_end
    .catchall {{:novadeck_try_{cls.split('/')[-1][:-1]}_start .. :novadeck_try_{cls.split('/')[-1][:-1]}_end}} :novadeck_catch_{cls.split('/')[-1][:-1]}
    goto :novadeck_done_{cls.split('/')[-1][:-1]}
    :novadeck_catch_{cls.split('/')[-1][:-1]}
    move-exception v0
    :novadeck_done_{cls.split('/')[-1][:-1]}

"""
if "nsd" in BY_HAND[sdk]:
    block += f"""    :novadeck_try_nsd_start
    iget-object v0, {this}, Lcom/android/server/SystemServer;->mSystemContext:Landroid/content/Context;
    invoke-static {{v0}}, Lcom/android/server/NsdService;->create(Landroid/content/Context;)Lcom/android/server/NsdService;
    move-result-object v1
    const-string v0, "servicediscovery"
    invoke-static {{v0, v1}}, Landroid/os/ServiceManager;->addService(Ljava/lang/String;Landroid/os/IBinder;)V
    :novadeck_try_nsd_end
    .catchall {{:novadeck_try_nsd_start .. :novadeck_try_nsd_end}} :novadeck_catch_nsd
    goto :novadeck_done_nsd
    :novadeck_catch_nsd
    move-exception v0
    :novadeck_done_nsd

"""
if "hwprops" in BY_HAND[sdk]:
    block += f"""    :novadeck_try_hwprops_start
    new-instance v1, Lcom/android/server/HardwarePropertiesManagerService;
    iget-object v0, {this}, Lcom/android/server/SystemServer;->mSystemContext:Landroid/content/Context;
    invoke-direct {{v1, v0}}, Lcom/android/server/HardwarePropertiesManagerService;-><init>(Landroid/content/Context;)V
    const-string v0, "hardware_properties"
    invoke-static {{v0, v1}}, Landroid/os/ServiceManager;->addService(Ljava/lang/String;Landroid/os/IBinder;)V
    :novadeck_try_hwprops_end
    .catchall {{:novadeck_try_hwprops_start .. :novadeck_try_hwprops_end}} :novadeck_catch_hwprops
    goto :novadeck_done_hwprops
    :novadeck_catch_hwprops
    move-exception v0
    :novadeck_done_hwprops

"""
if "# novadeck: restored services" not in s:
    s = s.replace(anchor, block + anchor)
open(p, "w").write(s)
