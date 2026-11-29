# Hyprland 0.57.2: `--verify-config` segfaults on exit when a Lua config calls `hl.timer`

Status: hypothesis CONFIRMED from the v0.57.2 source (tarball read). Already reported
upstream as hyprwm/Hyprland#16591 (0.56.2, x86_64; auto-closed by the bot because users may
no longer open issues). Still unfixed on `main` (checked: `cleanTimers()` unchanged at
`main` 1989e61, 2026-11-11). Latest release is v0.57.2.

> **Upstream AI policy** (hyprwm/.github `policies/AI_USAGE.md`): an AI must not write
> issues/discussions/PRs, and any AI use must be disclosed in detail. Section 1 is a draft
> for a **human** to review, rewrite and post as a *Discussion* (issues are closed by bot).
> Disclose that the root-cause trace and this draft were AI-assisted.

## 1. Draft for upstream (Discussion; reference #16591)

**Title:** `--verify-config` segfaults (exit 139) at teardown when a Lua config creates an `hl.timer` (`cleanTimers` without event loop) - still on v0.57.2 / main

**Version:** Hyprland 0.57.2 (Arch Linux ARM `hyprland 0.57.2-1`, aarch64), commit
11cbc6c577b84ffb1edf4df3fc5b6128c3ae6947. Same bug reported on x86_64 / 0.56.2 in #16591.

**Repro** (`/tmp/timer.lua`):
```lua
hl.config({ general = { gaps_in = 1 } })
hl.timer(function() end, { timeout = 1000, type = "oneshot" })
```
```sh
Hyprland --verify-config -c /tmp/timer.lua; echo $?
```
**Expected:** `config ok`, exit 0 (identical config without the `hl.timer` line does exactly this).
**Actual:** SIGSEGV, exit 139; `config ok` is not seen. A real session is unaffected.

**Backtrace** (core dump, symbols from the binary):
```
#0 CEventLoopManager::removeTimer(CSharedPointer<CEventLoopTimer>)
#1 Config::Lua::CConfigManager::cleanTimers()
#2 Config::Lua::CConfigManager::~CConfigManager()
#3 CUniquePointer<Config::IConfigManager>::decrement()
#4 main()
```

**Root cause** (all paths relative to the v0.57.2 tree):
- `src/Compositor.cpp:192-194` / `:278-286`: with `--verify-config` the ctor returns early and
  `initServer()` only creates Keybinds/Animation/ConfigManager, calls `Config::mgr()->init()`,
  prints the result and returns. `initManagers(STAGE_PRIORITY)` (`:303`), the only place that
  runs `g_pEventLoopManager = makeUnique<CEventLoopManager>(...)` (`:660`), is never reached, so
  `g_pEventLoopManager` stays a null `UP<>` (`src/managers/eventLoop/EventLoopManager.hpp:116`).
- `src/config/lua/bindings/LuaBindingsToplevel.cpp:457-459`: `hl.timer` already knows this:
  `mgr->m_luaTimers.emplace_back(timer); if (g_pEventLoopManager) g_pEventLoopManager->addTimer(timer);`
  so the timer is kept in `m_luaTimers` but never registered.
- `src/main.cpp:291-295`: `if (verifyConfig) { ... Config::mgr().reset(); return !verify; }`
  runs `~CConfigManager` (`src/config/lua/ConfigManager.cpp:425-428`) -> `cleanTimers()`.
- `src/config/lua/ConfigManager.cpp:466-472`: `cleanTimers()` calls
  `g_pEventLoopManager->removeTimer(t)` (`:469`) **unguarded** for every entry of
  `m_luaTimers`. With a null manager, `removeTimer` reads `m_timers.timers`
  (`src/managers/eventLoop/EventLoopManager.cpp:159-164`) through `this == nullptr` -> SIGSEGV.
- Only crashes when `m_luaTimers` is non-empty (empty loop never dereferences).

**Suggested fix** (derived from v0.57.2 source; **UNVERIFIED, not compiled/tested**):
```diff
--- a/src/config/lua/ConfigManager.cpp
+++ b/src/config/lua/ConfigManager.cpp
@@ -466,7 +466,8 @@
 void CConfigManager::cleanTimers() {
     for (const auto& t : m_luaTimers) {
         t->cancel();
-        g_pEventLoopManager->removeTimer(t);
+        if (g_pEventLoopManager)
+            g_pEventLoopManager->removeTimer(t);
     }
     m_luaTimers.clear();
 }
```
(Hunk header line numbers are from the tag; adjust if applying to `main`. The one-shot callback
at `LuaBindingsToplevel.cpp:452` also calls `removeTimer` unguarded, but only runs from the
event loop, so it cannot hit the null case.)

## 2. Confirmed vs inferred

Confirmed (source, v0.57.2): verify mode never constructs `g_pEventLoopManager`; `hl.timer`
guards it, `cleanTimers()` does not; `main()` destroys the config manager in verify mode;
backtrace frames #0-#4 match this call chain exactly.
Confirmed (measurement, aarch64): exit 139 with `hl.timer`, exit 0 + "config ok" without;
Omarchy 4.5.0 Lua config (7 files use `hl.timer`) crashes the same way.
Architecture independence: **yes** by construction - null-pointer member call, no
arch-specific code (also reported on x86_64 in #16591). Not re-run on x86_64 by us.
Real session: **not affected**. `CCompositor::cleanup()` resets `Config::mgr()`
(`src/Compositor.cpp:631`) before `g_pEventLoopManager.reset()` (`:638`), and `reload()`'s
`cleanTimers()` (`ConfigManager.cpp:680`) runs with the manager alive. Matches the observation.
Inferred (not tested): why `config ok` is not printed. `std::println` in `Compositor.cpp:284`
goes to a pipe-buffered stdout, and the verify path installs no SIGSEGV handler (it is
installed only after the `m_onlyConfigVerification` early return, `:297-300`), so buffered
output may be lost at the crash. Not verified; treat the missing output as unreliable.
Unverified: the diff above has not been compiled.

## 3. Workaround for validation (without trusting the exit code)

1. Treat exit **139 as inconclusive**, never as pass or fail of the config itself.
2. Outside a session, set dummy env so the config loads cleanly. Without them the verify run
   printed a bogus Lua error (`hl.env` with a nil value, e.g. `startup-cursor.lua:78`, same
   as omacom/omarchy#16150) that is unrelated to config validity:
   ```sh
   export XDG_RUNTIME_DIR=$(mktemp -d) HYPRLAND_INSTANCE_SIGNATURE=dummy OMARCHY_PATH=/usr/share/omarchy
   stdbuf -o0 -e0 Hyprland --verify-config -c "$CFG" >out.log 2>&1; rc=$?   # stdbuf: [INFERENCE] avoids lost buffered output
   grep -Ei 'Lua error|ERR \]' out.log && echo FAIL          # real errors are printed before teardown
   grep -q 'config ok' out.log && echo PASS
   [ $rc -eq 139 ] && ! grep -Eqi 'Lua error' out.log && echo INCONCLUSIVE   # fall back to step 3
   ```
3. Authoritative fallback: in a live session run `hyprctl reload; hyprctl configerrors`
   (empty output = ok). This path is not affected by the bug.
4. Avoid the crash: create timers only when a live loop exists, e.g. `#hl.get_monitors() > 0`
   or inside a `hyprland.start` handler (the validator has no monitors and never fires it;
   workaround from #16591; see also omacom/omarchy#16695).

## 4. Links consulted
- https://github.com/hyprwm/Hyprland/issues/16591 (existing report, closed by bot, suggests same fix)
- https://github.com/hyprwm/Hyprland/archive/refs/tags/v0.57.2.tar.gz (all file:line above)
- https://raw.githubusercontent.com/hyprwm/Hyprland/main/src/config/lua/ConfigManager.cpp (still unguarded)
- https://github.com/omacom/omarchy/pull/16150 and /pull/16695 (Omarchy side; open)
- https://github.com/hyprwm/.github/blob/main/policies/AI_USAGE.md
- https://github.com/hyprwm/Hyprland/discussions (where upstream now wants reports)
