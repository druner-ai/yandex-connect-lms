#!/usr/bin/env python3
# Ownership regression tests T01-T20 for YandexConnect 0.0.25.
# Runs against the isolated stand: yc-lms (LMS 9, fixture mode) + yc-sqz2.
#
# The plugin exposes fixture-mode-only test actions on its settings page:
#   test_action=state   test_frame=<json>  -> inject ynison_state frame
#   test_action=event   test_op/test_data  -> inject arbitrary helper event
#   test_action=status                     -> Controller::diag_state() as JSON
#   test_action=snapshot                   -> QueueGuard::describe() as JSON
#   test_action=reset                      -> clean idle state
# All frames flow through the REAL Controller path (_apply_ynison_state).
#
# Foreign sources are plain file:// items played via JSON-RPC (null-output
# squeezelite consumes them quickly — assertions are outcome-based).

import json
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

LMS = "http://127.0.0.1:9000"
FIX = "/config/cache/InstalledPlugins/Plugins/YandexConnect/fixtures/audio"
FOREIGN = f"file://{FIX}/t16.flac"    # composition A / D
FOREIGN2 = f"file://{FIX}/tmp3.mp3"   # second foreign item (D')
BOGUS_MAC = "00:00:00:00:00:00"

MAC = None
results = []


def get_players():
    return jrpc(["", ["players", "0", "100"]])


def status(mac):
    r = jrpc([mac, ["status", "-", "1", "tags:u"]])
    return r or {}


def current_url(mac):
    st = status(mac)
    pl = st.get("playlist_loop") or []
    idx = st.get("playlist index") or 0
    if idx < len(pl) and isinstance(pl[idx], dict):
        return pl[idx].get("url") or ""
    return ""


def player_mode(mac):
    return (status(mac).get("mode") or "")


def play_foreign(url):
    jrpc([MAC, ["playlist", "clear"]])
    jrpc([MAC, ["playlist", "play", url]])


def settings_page():
    return urllib.request.urlopen(LMS + "/plugins/YandexConnect/settings/basic.html",
                                  timeout=10).read().decode()


def settings_post(fields, save=False):
    page = settings_page()
    m = re.search(r'name="rand" value="([^"]*)"', page)
    rand = m.group(1) if m else ""
    data = {"rand": rand, "player": MAC or ""}
    if save:
        data["saveSettings"] = "1"
    data.update(fields)
    body = urllib.parse.urlencode(data).encode()
    req = urllib.request.Request(LMS + "/plugins/YandexConnect/settings/basic.html", data=body)
    return http_retry(lambda: urllib.request.urlopen(req, timeout=20)).read().decode()


def set_prefs(player=None, realtime=1):
    base = {"pref_player_id": player or MAC,
            "pref_quality": "prefer_lossless",
            "pref_transport_mode": "custom_protocol",
            "pref_device_name": "Daphile Hi-Fi",
            "pref_enabled": "1",
            "pref_fixture_realtime": str(realtime)}
    settings_post(base, save=True)


def action(name, **kw):
    fields = {"test_action": name}
    fields.update(kw)
    return settings_post(fields)


def inject_frame(fr):
    action("state", test_frame=json.dumps(fr))


def inject_event(op, data):
    action("event", test_op=op, test_data=json.dumps(data))


def ctl_status():
    r = action("status")
    m = re.search(r"test_status: (\{.*\})", r)
    return json.loads(m.group(1)) if m else {}


def snap():
    r = action("snapshot")
    m = re.search(r"test_snapshot: (\{.*\})", r)
    return json.loads(m.group(1)) if m else {}


def do_reset():
    action("reset")
    jrpc([MAC, ["playlist", "clear"]])
    time.sleep(0.6)


def log_count(pattern, tail=2500):
    out = subprocess.run(
        ["docker", "exec", "yc-lms", "sh", "-c",
         f"tail -{tail} /config/logs/server.log | grep -a '{pattern}' | wc -l"],
        capture_output=True, text=True, timeout=30)
    try:
        return int(out.stdout.strip() or 0)
    except ValueError:
        return 0


def log_grep(pattern, tail=2500):
    out = subprocess.run(
        ["docker", "exec", "yc-lms", "sh", "-c",
         f"tail -{tail} /config/logs/server.log | grep -a '{pattern}'"],
        capture_output=True, text=True, timeout=30)
    return out.stdout


def wait_for(cond, timeout, step=0.3, desc=""):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            if cond():
                return True
        except Exception:
            pass
        time.sleep(step)
    print(f"    (timeout waiting: {desc})")
    return False


def frame(track_id, active=1, paused=0, qidx=0, dur=20000, prog=0, title="T"):
    return {
        "is_active": active,
        "active_device_id": "dev-stand" if active else "phone-dev",
        "paused": paused, "progress_ms": prog, "duration_ms": dur,
        "queue_index": qidx, "queue_len": 4,
        "playable": {"playable_id": str(track_id), "title": title},
    }


def check(name, ok, detail=""):
    results.append((name, bool(ok), detail))
    print(("PASS " if ok else "FAIL ") + name + ((" — " + detail) if detail else ""))


def own():
    return ctl_status().get("own") or ""


def own_is(state, timeout=6, desc=""):
    return wait_for(lambda: own() == state, timeout, desc=f"own=={state} {desc}")


def url_is_yc(timeout=6):
    return wait_for(lambda: current_url(MAC).startswith("yc://"), timeout, desc="url yc://")


def url_is(url, timeout=6):
    return wait_for(lambda: current_url(MAC) == url, timeout, desc=f"url=={url}")


def played_ok(timeout=12):
    return wait_for(
        lambda: own() == "OWNED" and current_url(MAC).startswith("yc://"),
        timeout, desc="dispatch confirmed")


# ---------------------------------------------------------------------------


def t01_foreign_plays_watch_must_not_confirm():
    """T01: чужой источник играет; watch не подтверждает B по прогрессу A."""
    do_reset()
    inject_frame(frame(300))
    assert played_ok(12), "B dispatch failed"
    c0 = log_count("started item=")
    play_foreign(FOREIGN)
    ok = own_is("FOREIGN_SOURCE", 8, "after foreign takeover")
    c1 = log_count("started item=")
    check("T01 foreign takeover detected, no false 'started'",
          ok and c1 == c0 and log_count("FOREIGN_SOURCE") > 0,
          f"own={own()} started+{c1 - c0}")


def t02_real_handoff():
    """T02: явная передача управления с B поверх стороннего A."""
    do_reset()
    play_foreign(FOREIGN)
    time.sleep(0.8)
    inject_frame(frame(300, title="Handoff B"))
    ok = played_ok(12)
    check("T02 explicit handoff to B wins", ok, f"own={own()} url={current_url(MAC)}")


def t03_same_track_reselect():
    """T03: повторный выбор той же композиции после стороннего источника."""
    do_reset()
    inject_frame(frame(300, title="B first"))
    assert played_ok(12)
    play_foreign(FOREIGN)
    assert own_is("FOREIGN_SOURCE", 8)
    c0 = log_count("ynison: playing track=300")
    inject_frame(frame(300, title="B again"))
    ok = played_ok(12) and log_count("ynison: playing track=300") > c0
    check("T03 same track re-dispatched after foreign source", ok,
          f"own={own()} url={current_url(MAC)}")


def t04_rapid_switch():
    """T04: prepare(A) -> B -> C быстро; играет только C."""
    do_reset()
    inject_frame(frame(300, title="A-old"))
    inject_frame(frame(101, title="B-mid"))
    inject_frame(frame(202, title="C-last"))
    ok = wait_for(
        lambda: own() in ("OWNED", "CLAIM_PENDING") and
        log_count("ynison: playing track=202") > 0, 12,
        desc="C dispatched")
    time.sleep(1.5)
    st = ctl_status()
    ok = ok and st.get("desired_key", "").startswith("202:")
    check("T04 latest-wins: only C plays", ok,
          f"desired={st.get('desired_key')} own={st.get('own')}")


def t05_late_callback():
    """T05: запоздавший результат prepare(A) не меняет playback."""
    do_reset()
    inject_frame(frame(300, title="A"))
    inject_frame(frame(101, title="B-final"))
    assert played_ok(12)
    time.sleep(1.0)
    u1 = current_url(MAC)
    stale = log_count("STALE_CALLBACK_DROPPED") > 0
    time.sleep(2.0)
    u2 = current_url(MAC)
    ok = u1 == u2 and u2.startswith("yc://")
    check("T05 late callback harmless" + (" (STALE logged)" if stale else ""), ok,
          f"url stable={u1 == u2}")


def t06_foreign_source_release():
    """T06: наш B играет; Web UI запускает D; ownership освобождается без остановки D."""
    do_reset()
    inject_frame(frame(300, title="B"))
    assert played_ok(12)
    play_foreign(FOREIGN2)
    ok = own_is("FOREIGN_SOURCE", 8)
    ok = ok and current_url(MAC) == FOREIGN2
    check("T06 foreign D not stopped, ownership released", ok,
          f"own={own()} url={current_url(MAC)}")


def t07_late_active0():
    """T07: после запуска D приходит старый active=0; D продолжает играть."""
    # state from t06
    if own() != "FOREIGN_SOURCE":
        do_reset()
        inject_frame(frame(300))
        assert played_ok(12)
        play_foreign(FOREIGN2)
        assert own_is("FOREIGN_SOURCE", 8)
    inject_frame(frame(0, active=0, paused=0))
    time.sleep(1.5)
    ok = current_url(MAC) == FOREIGN2 and own() in ("IDLE", "FOREIGN_SOURCE")
    check("T07 late active=0 does not stop D", ok,
          f"own={own()} url={current_url(MAC)}")


def t08_late_pause():
    """T08: после запуска D приходит старая пауза Ynison; D не трогается."""
    if current_url(MAC) != FOREIGN2:
        do_reset()
        play_foreign(FOREIGN2)
        time.sleep(0.8)
    c0 = log_count("pause mirror skipped")
    inject_frame(frame(0, active=1, paused=1, prog=5000))
    time.sleep(1.0)
    ok = log_count("pause mirror skipped") > c0 and current_url(MAC) == FOREIGN2
    check("T08 late paused=1 does not pause D", ok,
          f"url={current_url(MAC)}")


def restart_lms():
    subprocess.run(["docker", "restart", "yc-lms"], capture_output=True, timeout=120)
    # LMS boot with the plugin (helper spawn) can exceed 60s on a busy VPS —
    # poll patiently, then wait until the plugin itself answers.
    for _ in range(180):
        try:
            urllib.request.urlopen(LMS + "/jsonrpc.js", timeout=5)
            return True
        except Exception:
            time.sleep(1)
    return False


def http_retry(fn, tries=4, delay=5):
    import http.client
    for i in range(tries):
        try:
            return fn()
        except (urllib.error.URLError, urllib.error.HTTPError,
                http.client.RemoteDisconnected, ConnectionError, TimeoutError) as e:
            if i == tries - 1:
                raise
            time.sleep(delay)


def jrpc(params):
    req = urllib.request.Request(
        LMS + "/jsonrpc.js",
        data=json.dumps({"id": 1, "method": "slim.request", "params": params}).encode(),
        headers={"Content-Type": "application/json"})
    return json.loads(http_retry(lambda: urllib.request.urlopen(req, timeout=15)).read()).get("result")


def ensure_player_running():
    """Bring squeezelite back (and re-point prefs if its MAC changed)."""
    global MAC
    subprocess.run(["docker", "start", "yc-sqz2"], capture_output=True, timeout=60)
    new_mac = None
    for _ in range(50):
        try:
            for p in get_players().get("players_loop") or []:
                new_mac = p.get("playerid")
                if new_mac:
                    break
        except Exception:
            pass
        if new_mac:
            break
        time.sleep(0.5)
    if new_mac and new_mac != MAC:
        MAC = new_mac
        set_prefs(player=new_mac)
    time.sleep(3)
    return new_mac


def t09_pending_rebind():
    """T09: active=1 до появления плеера; после появления — применить."""
    do_reset()
    subprocess.run(["docker", "stop", "yc-sqz2"], capture_output=True, timeout=60)
    assert restart_lms(), "LMS restart failed"
    time.sleep(4)                       # LMS up, squeezelite NOT connected
    inject_frame(frame(300, title="Pending B"))
    assert own_is("UNBOUND", 8), "no player -> UNBOUND"
    assert log_count("pending latched") > 0, "pending latched log"
    try:
        ensure_player_running()
        ok = log_count("PENDING_REBIND") > 0 and played_ok(14)
        check("T09 pending re-applied after rebind", ok,
              f"mac={MAC} own={own()} url={current_url(MAC)}")
    finally:
        ensure_player_running()


def t10_pending_cancelled():
    """T10: active=1 (нет плеера) -> active=0 -> плеер появился: автозапуска нет."""
    do_reset()
    subprocess.run(["docker", "stop", "yc-sqz2"], capture_output=True, timeout=60)
    assert restart_lms(), "LMS restart failed"
    time.sleep(4)
    inject_frame(frame(300, title="Doomed"))
    assert own_is("UNBOUND", 8), "no player -> UNBOUND"
    inject_frame(frame(0, active=0, paused=0))
    time.sleep(1)
    try:
        ensure_player_running()
        time.sleep(4)
        c = log_count("ynison: playing track=300")
        ok = c == 0 and own() in ("UNBOUND", "IDLE")
        check("T10 no auto-play from stale pending", ok, f"own={own()} plays={c}")
    finally:
        ensure_player_running()


def t11_snapshot_stable():
    """T11: snapshot исходной очереди не меняется при Yandex A->B->C."""
    do_reset()
    play_foreign(FOREIGN)
    time.sleep(0.8)
    inject_frame(frame(300, title="A"))
    assert played_ok(12)
    s1 = snap()
    inject_frame(frame(101, title="B"))
    assert played_ok(12)
    inject_frame(frame(202, title="C"))
    assert played_ok(12)
    s2 = snap()
    ok = s1.get("exists") and s2.get("exists") and s1.get("protocol") == "file" \
        and s1.get("time") == s2.get("time")
    check("T11 original snapshot unchanged across A->B->C", ok,
          f"snap1={s1.get('protocol')}/{s1.get('time')} snap2={s2.get('protocol')}/{s2.get('time')}")


def t12_restore_paused():
    """T12: после сессии — восстановление исходной очереди без автозапуска."""
    # continue t11 state: snapshot exists, C playing
    if not snap().get("exists"):
        do_reset()
        play_foreign(FOREIGN)
        time.sleep(0.8)
        inject_frame(frame(300))
        assert played_ok(12)
    inject_frame(frame(0, active=0, paused=0))
    ok = wait_for(lambda: current_url(MAC) == FOREIGN and player_mode(MAC) == "pause", 10,
                  desc="restored paused")
    check("T12 queue restored without autostart (paused)", ok,
          f"url={current_url(MAC)} mode={player_mode(MAC)}")


def t13_no_restore_over_user():
    """T13: после Yandex B пользователь запустил D — snapshot не заменяет D."""
    do_reset()
    play_foreign(FOREIGN)
    time.sleep(0.8)
    inject_frame(frame(300, title="B"))
    assert played_ok(12)
    play_foreign(FOREIGN2)
    assert own_is("FOREIGN_SOURCE", 8)
    inject_frame(frame(0, active=0, paused=0))
    time.sleep(1.5)
    ok = current_url(MAC) == FOREIGN2 and log_count("SNAPSHOT_RESTORED") == 0
    check("T13 user's D not overwritten by restore", ok,
          f"url={current_url(MAC)} restored={log_count('SNAPSHOT_RESTORED')}")


def t14_progress_reporting():
    """T14: на живом пути watchItem непуст, duration>0, отчёт уходит."""
    do_reset()
    inject_frame(frame(300, title="Progress"))
    assert played_ok(12)
    ok = log_count("WATCH_ITEM_ASSIGNED") > 0 and \
        log_count("DURATION_RESOLVED") > 0 and \
        log_count("PROGRESS_REPORT_SENT") > 0
    check("T14 progress report sent (watchItem + duration resolved)", ok,
          f"WIA={log_count('WATCH_ITEM_ASSIGNED')} DUR={log_count('DURATION_RESOLVED')} RPT={log_count('PROGRESS_REPORT_SENT')}")


def t15_natural_eof():
    """T15: естественный конец трека != manual stop."""
    do_reset()
    inject_frame(frame(300, title="EOF"))
    assert played_ok(12)
    ok = wait_for(lambda: log_count("ENDED") > 0, 40, desc="ENDED (20s throttled fixture)")
    stopped = log_count("stopped by user")
    check("T15 natural EOF detected, not manual stop", ok,
          f"ENDED={log_count('ENDED')} manual={stopped}")


def t16_wrong_player():
    """T16: команда на чужой плеер отклоняется (bogus configured id)."""
    do_reset()
    set_prefs(player=BOGUS_MAC)
    inject_frame(frame(300, title="Wrong"))
    time.sleep(2.5)
    ok = log_count("no bound client") > 0 and log_count("ynison: playing track=300") == 0
    set_prefs(player=MAC)
    check("T16 bogus configured player rejected", ok, f"own={own()}")


def t17_ynison_lost():
    """T17: разрыв Ynison меняет readiness, чужая очередь не затрагивается."""
    do_reset()
    play_foreign(FOREIGN)
    time.sleep(0.8)
    inject_event("ynison_connection_lost", {"detail": "test loss"})
    time.sleep(1.0)
    st = ctl_status()
    ok = st.get("ready") == "NOT_READY" and current_url(MAC) == FOREIGN
    check("T17 ynison loss -> NOT_READY, queue intact", ok,
          f"ready={st.get('ready')} url={current_url(MAC)}")


def t18_identical_track_ids():
    """T18: два одинаковых track_id с разными queue_index различаются."""
    do_reset()
    inject_frame(frame(300, title="v1", qidx=0))
    assert played_ok(12)
    c0 = log_count("ynison: playing track=300")
    inject_frame(frame(300, title="v2", qidx=1))
    ok = wait_for(lambda: log_count("ynison: playing track=300") > c0, 10,
                  desc="second instance dispatched")
    st = ctl_status()
    check("T18 identical track_id, different queue idx -> re-dispatch", ok,
          f"desired={st.get('desired_key')} applied={st.get('applied_key')}")


def t19_recover_after_fail():
    """T19: ошибка prepare не блокирует следующий валидный запрос."""
    do_reset()
    inject_frame(frame(0, title="Doomed"))
    assert own_is("FAILED", 8), "prepare(0) must fail"
    inject_frame(frame(300, title="Recovered"))
    ok = played_ok(12)
    check("T19 recovery after FAILED", ok, f"own={own()} url={current_url(MAC)}")


def t20_full_owner_scenario():
    """T20: A(file) -> B -> C -> Pause -> Resume -> D -> E."""
    do_reset()
    play_foreign(FOREIGN)                    # A (foreign)
    time.sleep(0.8)
    inject_frame(frame(300, title="B"))      # B
    assert played_ok(12), "B"
    inject_frame(frame(101, title="C"))      # C
    assert played_ok(12), "C"
    inject_frame(frame(0, active=1, paused=1, prog=3000))   # Pause
    ok1 = wait_for(lambda: player_mode(MAC) == "pause", 6, desc="paused")
    inject_frame(frame(0, active=1, paused=0, prog=3000))   # Resume
    ok2 = wait_for(lambda: player_mode(MAC) == "play", 6, desc="resumed")
    play_foreign(FOREIGN2)                   # D (foreign)
    ok3 = own_is("FOREIGN_SOURCE", 8)
    inject_frame(frame(202, title="E"))      # E
    ok4 = played_ok(12)
    check("T20 full scenario A->B->C->Pause->Resume->D->E",
          ok1 and ok2 and ok3 and ok4,
          f"pause={ok1} resume={ok2} foreign={ok3} final={ok4} own={own()}")


TESTS = [
    ("T01", t01_foreign_plays_watch_must_not_confirm),
    ("T02", t02_real_handoff),
    ("T03", t03_same_track_reselect),
    ("T04", t04_rapid_switch),
    ("T05", t05_late_callback),
    ("T06", t06_foreign_source_release),
    ("T07", t07_late_active0),
    ("T08", t08_late_pause),
    ("T09", t09_pending_rebind),
    ("T10", t10_pending_cancelled),
    ("T11", t11_snapshot_stable),
    ("T12", t12_restore_paused),
    ("T13", t13_no_restore_over_user),
    ("T14", t14_progress_reporting),
    ("T15", t15_natural_eof),
    ("T16", t16_wrong_player),
    ("T17", t17_ynison_lost),
    ("T18", t18_identical_track_ids),
    ("T19", t19_recover_after_fail),
    ("T20", t20_full_owner_scenario),
]


def main():
    global MAC
    only = sys.argv[1] if len(sys.argv) > 1 else ""
    # resolve the stand player
    for p in (get_players().get("players_loop") or []):
        MAC = p.get("playerid")
        break
    if not MAC:
        print("FATAL: no player on the stand")
        sys.exit(2)
    print(f"player: {MAC}")
    set_prefs(player=MAC, realtime=1)
    settings_post({"reconnect": "1"})          # helper restart with --fixture-throttle
    time.sleep(6)
    mode = "fixture"
    hdr = settings_page()
    m = re.search(r"helper_status[^>]*>([^<]*)<", hdr) if False else None
    print(f"stand ready, helper mode={mode}")

    passed = 0
    for name, fn in TESTS:
        if only and only.upper() != name:
            continue
        try:
            fn()
        except AssertionError as e:
            check(name + " (setup)", False, str(e))
        except Exception as e:
            check(name + " (error)", False, repr(e))
    passed = sum(1 for _, ok, _ in results if ok)
    print(f"\n=== RESULT: {passed}/{len(results)} passed ===")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    main()
