import asyncio

from novadeck_control.gamepad import Session, gamepad_status, has_gamepad
from novadeck_control.panel import (
    panel_calibrate,
    panel_revert,
    panel_save,
    panel_set,
    panel_status,
)
from novadeck_control.power import (
    power_status,
    reset_fan_curve,
    set_cpu_scheduler,
    set_fan_curve,
)
from novadeck_control.steam import installed_games
from novadeck_control.system import hdr_panel, os_version
from novadeck_control.tweaks import load_base_thunks, load_fex_profiles, load_tweaks, save_tweaks


class Plugin:
    # Offload blocking work (file IO, busctl) to a thread so a slow call can't stall
    # Decky's asyncio loop.
    async def get_config(self):
        return await asyncio.to_thread(self._build_config)

    async def get_installed_games(self):
        return await asyncio.to_thread(installed_games)

    async def save_tweaks(self, data):
        return await asyncio.to_thread(save_tweaks, data)

    async def get_power_status(self):
        return await asyncio.to_thread(power_status)

    async def set_cpu_scheduler(self, scheduler):
        return await asyncio.to_thread(set_cpu_scheduler, scheduler)

    async def set_fan_curve(self, pwms):
        return await asyncio.to_thread(set_fan_curve, pwms)

    async def reset_fan_curve(self, every=False):
        return await asyncio.to_thread(reset_fan_curve, every)

    async def get_panel_status(self):
        return await asyncio.to_thread(panel_status)

    # Blocks for up to CALIBRATE_TIMEOUT; to_thread keeps Decky's loop live while it runs.
    async def calibrate_panel(self):
        return await asyncio.to_thread(panel_calibrate)

    async def set_panel(self, rate, value):
        return await asyncio.to_thread(panel_set, rate, value)

    async def save_panel(self, rate):
        return await asyncio.to_thread(panel_save, rate)

    async def revert_panel(self, rate):
        return await asyncio.to_thread(panel_revert, rate)

    async def get_gamepad_status(self):
        return await asyncio.to_thread(gamepad_status)

    # Every calibration write goes through the one Session: it serialises them and remembers an
    # unsaved preview, which it reverts if the page never does (unload, the grab's watchdog).
    async def gamepad_preview(self, request):
        return await asyncio.to_thread(self._session().preview, request)

    async def gamepad_save(self, request):
        return await asyncio.to_thread(self._session().save, request)

    async def gamepad_revert(self):
        return await asyncio.to_thread(self._session().revert)

    async def gamepad_reset(self):
        return await asyncio.to_thread(self._session().reset)

    # The calibration page's input: hold the pad away from Steam while the wizard runs (see
    # gamepad.py), and poll its raw sample + released face buttons. sample() is called ~30x/s and
    # only reads the pad's own sysfs file and a list, so it stays on the loop.
    async def gamepad_grab(self, input_name):
        return await asyncio.to_thread(self._session().grab.start, input_name)

    async def gamepad_sample(self):
        return self._session().grab.sample()

    async def gamepad_release(self):
        await asyncio.to_thread(self._session().grab.release)
        return {"released": True}

    async def _unload(self):
        if getattr(self, "_gamepad", None) is not None:
            await asyncio.to_thread(self._gamepad.shutdown)

    def _session(self):
        if getattr(self, "_gamepad", None) is None:
            self._gamepad = Session()
        return self._gamepad

    @staticmethod
    def _build_config():
        return {
            "tweaks": load_tweaks(),
            "fexProfiles": load_fex_profiles(),
            "fexThunks": load_base_thunks(),
            "power": power_status(),
            "osVersion": os_version(),
            "hdrPanel": hdr_panel(),
            "gamepad": has_gamepad(),
        }
