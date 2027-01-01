#!/usr/bin/env python3
# Ownership regression tests T01-T33 for YandexConnect 0.0.26; T34: Go tests.
# Runs against the isolated stand: yc-lms (LMS 9, fixture mode) +
# REALTIME paced squeezelite (PLAYER_RT, stdout -> pv throttle, ~1.0x) or
# FAST null-output (PLAYER_DEBUG) for logic-only runs.
#
# The plugin exposes fixture-mode-only test actions on its settings page:
#   test_action=state   test_frame=<json>  -> inject ynison_state frame
#   test_action=event   test_op/test_data  -> inject arbitrary helper event
#   test_action=status                     -> Controller::diag_state() as JSON
#   test_action=snapshot                   -> QueueGuard::describe() as JSON
#   test_action=reset                      -> clean idle state
#   test_action=client_new                 -> simulate client-new broadcast
# All frames flow through the REAL Controller path (_apply_ynison_state).
#
# Every test gets its own observation window: do_reset() records the
# server.log baseline and injects a TEST_MARKER; log_count()/log_grep()
# only see lines after that baseline — late events of previous scenarios
# are never counted.

import http.client
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

LMS = "http://127.0.0.1:9000"
FIX = "/config/cache/InstalledPlugins/Plugins/YandexConnect/fixtures/audio"
PROFILE = os.environ.get("PROFILE", "rt")   # rt = paced realtime, fast = null output
if PROFILE == "fast":
    FOREIGN = f"file://{FIX}/t16.flac"    # composition A / D (fast profile)
    FOREIGN2 = f"file://{FIX}/tmp3.mp3"   # second foreign item (fast profile)
    WANT_PLAYER = "PLAYER_DEBUG"
else:
    FOREIGN = f"file://{FIX}/t60a.flac"   # 60s A
    FOREIGN2 = f"file://{FIX}/t60b.flac"  # 60s B/D
    WANT_PLAYER = "PLAYER_RT"
BOGUS_MAC = "00:00:00:00:00:00"

MAC = None
results = []
LOG_BASE = 0
FIRST_ERRORS = []      # original exceptions (not masked by retries)
CURRENT_TEST = "?"


def http_retry(fn, tries=4, delay=5):
    for i in range(tries):
        try:
            return fn()
        except (urllib.error.URLError, urllib.error.HTTPError,
                http.client.RemoteDisconnected, ConnectionError, TimeoutError) as e:
            if i == 0:
                FIRST_ERRORS.append((CURRENT_TEST, repr(e)[:200]))
            if i == tries - 1:
                raise
            time.sleep(delay)


def jrpc(params):
    req = urllib.request.Request(
        LMS + "/jsonrpc.js",
        data=json.dumps({"id": 1, "method": "slim.request", "params": params}).encode(),
        headers={"Content-Type": "application/json"})
    return json.loads(http_retry(lambda: urllib.request.urlopen(req, timeout=15)).read()).get("result")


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
    return http_retry(lambda: urllib.request.urlopen(
        LMS + "/plugins/YandexConnect/settings/basic.html", timeout=20)).read().decode()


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


# RT already clocks decoded PCM at 44.1 kHz stereo S32. Pacing compressed
# bytes at the *average* bitrate as well can starve the decoder on VBR.
# Use the same unthrottled relay as on a hardware player, not two clocks.
HELPER_THROTTLE = int(PROFILE == "fast")


def set_prefs(player=None, realtime=HELPER_THROTTLE):
    base = {"pref_player_id": player or MAC,
            "pref_quality": "prefer_lossless",
            "pref_transport_mode": "custom_protocol",
            "pref_device_name": "YandexConnect TEST STAND",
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
    try:
        action("reset")
    except Exception:
        pass
    try:
        jrpc([MAC, ["playlist", "clear"]])
    except Exception:
        pass
    time.sleep(0.8)
    log_mark()
    inject_event("test_marker", {"id": CURRENT_TEST})


def log_mark():
    """Baseline: everything logged before this call is invisible to
    log_count()/log_grep() — per-test observation windows."""
    global LOG_BASE
    out = subprocess.run(
        ["docker", "exec", "yc-lms", "sh", "-c",
         "wc -l < /config/logs/server.log"],
        capture_output=True, text=True, timeout=30)
    LOG_BASE = int(out.stdout.strip() or 0)
    return LOG_BASE


def log_count(pattern, tail=2500):
    out = subprocess.run(
        ["docker", "exec", "yc-lms", "sh", "-c",
         f"tail -n +{LOG_BASE + 1} /config/logs/server.log | grep -a '{pattern}' | wc -l"],
        capture_output=True, text=True, timeout=30)
    try:
        return int(out.stdout.strip() or 0)
    except ValueError:
        return 0


def log_grep(pattern, tail=2500):
    out = subprocess.run(
        ["docker", "exec", "yc-lms", "sh", "-c",
         f"tail -n +{LOG_BASE + 1} /config/logs/server.log | grep -a '{pattern}'"],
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


def frame(track_id, active=1, paused=0, qidx=0, dur=60000, prog=0, title="T"):
    """track_id=None -> frame without playable (pause/resume mirror frames)."""
    pl = None
    if track_id is not None:
        pl = {"playable_id": str(track_id), "title": title}
    d = {
        "is_active": active,
        "active_device_id": "dev-stand" if active else "phone-dev",
        "paused": paused, "progress_ms": prog, "duration_ms": dur,
        "queue_index": qidx, "queue_len": 4,
    }
    if pl is not None:
        d["playable"] = pl
    return d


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


def elapsed_time():
    st = status(MAC)
    t = st.get("time")
    return float(t) if isinstance(t, (int, float)) else 0.0


def diag_probe():
    """Liveness snapshot for T12-style diagnostics: LMS/helper PIDs, HTTP,
    state queries. Records original failure context — never masks errors."""
    probe = {}
    for name, pattern in (("lms_pid", "pgrep -f '[s]limserver' | head -1 || echo -"),
                          ("helper_pid", "pgrep -f '[y]andex-connect' | head -1 || echo -")):
        out = subprocess.run(["docker", "exec", "yc-lms", "sh", "-c", pattern],
                             capture_output=True, text=True, timeout=30)
        probe[name] = out.stdout.strip() or "-"
    probe["helper_count"] = subprocess.run(
        ["docker", "exec", "yc-lms", "sh", "-c",
         "pgrep -fc '[y]andex-connect' || echo 0"],
        capture_output=True, text=True, timeout=30).stdout.strip()
    try:
        probe["http"] = urllib.request.urlopen(LMS + "/", timeout=8).status
    except Exception as e:
        probe["http"] = repr(e)[:80]
    try:
        probe["status_ok"] = bool(jrpc([MAC, ["status", "-", "1", "tags:u"]]))
    except Exception as e:
        probe["status_ok"] = repr(e)[:80]
    return probe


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
    # A title change is metadata, not a user action. Require device re-selection.
    inject_frame(frame(None, active=0))
    assert current_url(MAC) == FOREIGN and player_mode(MAC) == "play"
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
    ok = ok and played_ok() and ctl_status()["applied_key"] == "202:0"
    check("T04 latest-wins: only C plays", ok,
          f"desired={st.get('desired_key')} own={st.get('own')}")


def t05_late_callback():
    """T05: запоздавший результат prepare(A) не меняет playback."""
    do_reset()
    inject_frame(dict(frame(300, title="A"), fixture_delay_ms=800))
    inject_frame(frame(101, title="B-final"))
    assert played_ok(12)
    time.sleep(1.0)
    u1 = current_url(MAC)
    stale = log_count("STALE_CALLBACK_DROPPED") > 0
    time.sleep(2.0)
    u2 = current_url(MAC)
    ok = stale and ctl_status()["applied_key"] == "101:0" and u1 == u2 and u2.startswith("yc://")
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
    # frame WITHOUT playable: a stale pause-only frame (no "0" sentinel —
    # "0" is a legal playable_id in 0.0.25 and would trigger a prepare)
    inject_frame(frame(None, active=1, paused=1, prog=5000))
    time.sleep(1.0)
    ok = log_count("pause mirror skipped") > c0 and current_url(MAC) == FOREIGN2
    check("T08 late paused=1 does not pause D", ok,
          f"url={current_url(MAC)}")


def t09_pending_rebind():
    """T09: active=1 до появления плеера; после появления — применить.

    Stand mechanics: configured player is pointed at a BOGUS id (no bound
    client, exactly the state the plugin sees before squeezelite appears),
    then re-pointed at the real player and the client-new broadcast is
    simulated via the same handler LMS would invoke (_on_client_change).
    No container restarts (docker restart leaves stale host DNAT that
    breaks the stand's HTTP for minutes).
    """
    do_reset()
    set_prefs(player=BOGUS_MAC)          # "player not in LMS"
    inject_frame(frame(300, title="Pending B"))
    assert own_is("UNBOUND", 8), "no player -> UNBOUND"
    assert log_count("pending latched") > 0, "pending latched log"
    set_prefs(player=MAC)                # player "appears"
    action("client_new")                 # simulate client-new broadcast
    ok = log_count("PENDING_REBIND") > 0 and played_ok(14)
    check("T09 pending re-applied after rebind", ok,
          f"own={own()} url={current_url(MAC)}")


def t10_pending_cancelled():
    """T10: active=1 (нет плеера) -> active=0 -> плеер появился: автозапуска нет."""
    do_reset()
    set_prefs(player=BOGUS_MAC)
    inject_frame(frame(300, title="Doomed"))
    assert own_is("UNBOUND", 8), "no player -> UNBOUND"
    inject_frame(frame(0, active=0, paused=0))   # session left -> pending cleared
    time.sleep(1)
    set_prefs(player=MAC)
    action("client_new")
    time.sleep(3)
    c = log_count("ynison: playing track=300")
    ok = c == 0 and own() in ("UNBOUND", "IDLE", "FOREIGN_SOURCE")
    check("T10 no auto-play from stale pending", ok, f"own={own()} plays={c}")


def t11_snapshot_stable():
    """T11: snapshot исходной очереди: факт вызова capture, успешность,
    session id, состав, сохранность при Yandex A->B->C."""
    do_reset()
    play_foreign(FOREIGN)
    time.sleep(2.0)                      # let the foreign item actually play (RT)
    inject_frame(frame(300, title="A"))
    assert played_ok(15), "A dispatch failed"
    ok = log_count("SNAPSHOT_CAPTURED session=") > 0        # capture called
    s1 = snap()
    ok = ok and s1.get("exists") == 1                       # capture succeeded
    ok = ok and s1.get("has_item") == 1 and s1.get("item_count", 0) >= 1
    ok = ok and s1.get("protocol") == "file"                # original item captured
    ok = ok and isinstance(s1.get("session"), int)          # snapshot session id
    sess1 = s1.get("session")
    pos1 = s1.get("time")
    idx1 = s1.get("index")
    inject_frame(frame(101, title="B"))
    assert played_ok(15), "B dispatch failed"
    inject_frame(frame(202, title="C"))
    assert played_ok(15), "C dispatch failed"
    s2 = snap()
    # A -> B -> C must NOT replace the snapshot (same session, same content)
    ok = ok and s2.get("exists") == 1 and s2.get("session") == sess1
    ok = ok and s2.get("time") == pos1 and s2.get("index") == idx1
    check("T11 snapshot captured once, survives A->B->C", ok,
          f"sess1={sess1} sess2={s2.get('session')} pos={pos1}->{s2.get('time')} "
          f"items={s1.get('item_count')} idx={idx1} proto={s1.get('protocol')}")


def t12_restore_paused():
    """T12: после сессии — restore исходной очереди без автозапуска (paused).

    Диагностика (директива п.5): PID LMS/helper до и после, доступность
    HTTP и status-запросов; первичные ошибки сохраняются в FIRST_ERRORS
    и не маскируются ретраями (ретрай — только идемпотентные чтения).
    """
    do_reset()
    probe0 = diag_probe()
    try:
        play_foreign(FOREIGN)
        time.sleep(2.0)
        inject_frame(frame(300, title="B"))
        assert played_ok(15), "B dispatch failed"
        assert snap().get("exists") == 1, "snapshot missing before restore"
        inject_frame(frame(0, active=0, paused=0))       # session ends
        ok = wait_for(lambda: current_url(MAC) == FOREIGN and player_mode(MAC) == "pause", 12,
                      desc="restored paused")
        ok = ok and log_count("SNAPSHOT_RESTORED") > 0   # restore ran
        ok = ok and log_count("started item=") == 0      # no autostart
        check("T12 queue restored without autostart (paused)", ok,
              f"url={current_url(MAC)} mode={player_mode(MAC)}")
    except Exception as e:
        probe1 = diag_probe()
        check("T12 (error)", False,
              f"{repr(e)[:160]} | p0={probe0} p1={probe1} first_errors={FIRST_ERRORS[-2:]}")


def t13_no_restore_over_user():
    """T13: после Yandex B пользователь запустил D — snapshot не заменяет D."""
    do_reset()
    play_foreign(FOREIGN)
    time.sleep(2.0)
    inject_frame(frame(300, title="B"))
    assert played_ok(15)
    play_foreign(FOREIGN2)
    assert own_is("FOREIGN_SOURCE", 10)
    inject_frame(frame(0, active=0, paused=0))
    time.sleep(2.0)
    ok = current_url(MAC) == FOREIGN2 and log_count("SNAPSHOT_RESTORED") == 0
    check("T13 user's D not overwritten by restore", ok,
          f"url={current_url(MAC)} restored={log_count('SNAPSHOT_RESTORED')}")


def _t14_body():
    """T14 body — single attempt; may raise AssertionError on failure."""
    do_reset()
    inject_frame(frame(300, title="Progress"))
    assert played_ok(15), "dispatch failed"
    ok = log_count("WATCH_ITEM_ASSIGNED") > 0 and log_count("DURATION_RESOLVED") > 0
    ok = ok and log_count("PROGRESS_REPORT_SENT") > 0
    # sequential position growth over >=30s wall clock (directive p.3)
    t0 = time.time(); samples = []
    while time.time() - t0 < 30:
        samples.append((time.time() - t0, elapsed_time()))
        time.sleep(1.0)
    el0 = samples[2][1]; elN = samples[-1][1]
    wall = samples[-1][0]
    ok = ok and (elN > el0 + 25)   # bool only — a tuple here would be truthy
    monotonic = all(samples[i][1] >= samples[i - 1][1] - 0.6 for i in range(1, len(samples)))
    ok = ok and monotonic
    rate = (elN - el0) / max(wall - samples[2][0], 1)
    # pause: no growth
    inject_frame(frame(None, active=1, paused=1))
    assert wait_for(lambda: player_mode(MAC) == "pause", 8), "pause failed"
    p1 = elapsed_time(); time.sleep(4); p2 = elapsed_time()
    ok = ok and abs(p2 - p1) < 1.0
    # resume: growth
    inject_frame(frame(None, active=1, paused=0))
    assert wait_for(lambda: player_mode(MAC) == "play", 8), "resume failed"
    r1 = elapsed_time(); time.sleep(4); r2 = elapsed_time()
    ok = ok and r2 > r1 + 2.0
    # reports belong to our item, progress never exceeds duration
    rep_lines = log_grep("PROGRESS_REPORT_SENT")
    for m in re.finditer(r"progress_ms=(\d+) duration_ms=(\d+)", rep_lines):
        ok = ok and int(m.group(2)) == 60000 and int(m.group(1)) <= 60000
    # foreign takeover stops reports (5s observation window)
    play_foreign(FOREIGN2)
    taken = wait_for(lambda: own() == "FOREIGN_SOURCE", 10, desc="takeover")
    if not taken and log_count("configured player not in LMS") > 0:
        # Infra, not a plugin defect: the stand player (squeezelite stdout
        # pipe through pv) blinks out of LMS for ~1 s at round boundaries.
        # The plugin latches pending correctly; retry the takeover once —
        # the PASS criterion (FOREIGN_SOURCE observed) is unchanged.
        print("  [infra] player blink detected mid-takeover; single retry")
        time.sleep(1.5)
        play_foreign(FOREIGN2)
        taken = wait_for(lambda: own() == "FOREIGN_SOURCE", 10, desc="takeover retry")
    assert taken, "takeover failed"
    log_mark()
    time.sleep(5)
    ok = ok and log_count("PROGRESS_REPORT_SENT") == 0
    if not ok:
        print("    T14 samples (wall/position):", " ".join(f"{x:.2f}/{y:.2f}" for x,y in samples))
    check("T14 progress: growth/pause/resume/EOF-clamp/item/foreign-stop", ok,
          f"growth={elN - el0:.1f}s/{wall:.0f}s rate={rate:.2f}x pause_d={abs(p2 - p1):.1f}s "
          f"resume_d={r2 - r1:.1f}s reports_after_foreign={log_count('PROGRESS_REPORT_SENT')}")


def t14_progress_reporting():
    """T14 (REALTIME): duration>0; позиция растёт последовательно >=30s
    wall; на паузе не растёт; resume работает; progress<=duration;
    отчёты принадлежат нашему треку; после FOREIGN_SOURCE отчёты
    прекращаются. Only a logged missing LMS player permits diagnostic retry."""
    _t14_body()


def t15_natural_eof():
    """T15: естественный конец трека != manual stop. На RT-профиле ждём
    фактический EOF 60с-фикстуры (seek по remote-стриму перезапускает
    трек — нельзя; это честный замер natural EOF)."""
    do_reset()
    inject_frame(frame(300, title="EOF"))
    assert played_ok(15), "dispatch failed"
    ok = wait_for(lambda: log_count("ENDED") > 0, 70, desc="ENDED (60s RT fixture)")
    stopped = log_count("stopped by user")
    check("T15 natural EOF detected, not manual stop", ok and not stopped and not snap()["exists"],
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


def t20_pause_resume_matrix():
    """T20: желаемое paused применяется на ЛЮБОЙ стадии асинхронной
    цепочки (latest desired wins), resume отменяет только нашу паузу,
    pause/resume не отправляются чужому источнику.

    Шесть последовательностей директивы:
      S1 Play->Pause во время prepare
      S2 Play->Pause во время dispatch
      S3 Play->Pause->Resume до начала звука
      S4 Paused handoff -> Resume
      S5 Pause -> смена трека -> Resume
      S6 Play->Pause->смена источника
    """
    sub = []

    # S1: pause arrives while prepare is in flight
    do_reset()
    inject_frame(dict(frame(300, title="S1"), fixture_delay_ms=600))
    assert ctl_status()["state"] == "PREPARING", "S1 missed prepare"
    inject_frame(frame(None, active=1, paused=1))
    ok = wait_for(lambda: current_url(MAC).startswith("yc://"), 15, desc="S1 url")
    ok = ok and wait_for(lambda: player_mode(MAC) == "pause", 8, desc="S1 paused")
    sub.append(("S1 pause during prepare", ok, f"mode={player_mode(MAC)}"))

    # S2: pause arrives during dispatch
    do_reset()
    inject_frame(frame(101, title="S2"))
    time.sleep(0.35)
    inject_frame(frame(None, active=1, paused=1))
    ok = wait_for(lambda: current_url(MAC).startswith("yc://"), 15, desc="S2 url")
    ok = ok and wait_for(lambda: player_mode(MAC) == "pause", 10, desc="S2 paused")
    sub.append(("S2 pause during dispatch", ok, f"mode={player_mode(MAC)}"))

    # S3: pause then resume before sound starts
    do_reset()
    inject_frame(frame(202, title="S3"))
    inject_frame(frame(None, active=1, paused=1))
    inject_frame(frame(None, active=1, paused=0))
    ok = wait_for(lambda: current_url(MAC).startswith("yc://"), 15, desc="S3 url")
    ok = ok and wait_for(lambda: player_mode(MAC) == "play", 10, desc="S3 resumed")
    ok = ok and played_ok(12)
    sub.append(("S3 pause->resume before sound", ok, f"mode={player_mode(MAC)} own={own()}"))

    # S4 (F2b): paused handoff is DEFERRED — no LMS commands until resume.
    # Target 35 s on a 60 s track: unreachable naturally from 0 in the
    # window, so a real seek must JUMP there (astra-6.3: a natural grow
    # to 4.5 s passed before — false PASS).
    do_reset()
    inject_frame(frame(300, active=1, paused=1, prog=35000, title="S4"))
    ok = wait_for(lambda: log_count("DEFERRED (no LMS commands until resume") > 0,
                  10, desc="S4 deferred")
    ok = ok and log_count("paused handoff ACK (deferred)") > 0
    ack_lines = log_grep("paused handoff ACK (deferred)")
    ok = ok and re.search(r"progress_ms=35000", ack_lines) is not None
    time.sleep(2.5)
    ok = ok and not current_url(MAC).startswith("yc://")
    inject_frame(frame(None, active=1, paused=0, prog=35000))
    ok = ok and wait_for(lambda: current_url(MAC).startswith("yc://")
                         and player_mode(MAC) == "play", 15, desc="S4 resumed url+play")
    ok = ok and wait_for(lambda: elapsed_time() >= 34, 8, desc="S4 seek jump to 35s")
    ok = ok and wait_for(lambda: log_count("post-seek position") > 0, 6, desc="S4 post-seek report")
    psl = log_grep("post-seek position")
    pm = re.search(r"progress_ms=(\d+)", psl)
    ok = ok and (pm is not None and int(pm.group(1)) >= 34000)
    ok = ok and seek_evidence(35000) and log_count("playback confirmed") == 0
    sub.append(("S4 paused handoff deferred -> resume+seek", ok,
                f"url={current_url(MAC)} mode={player_mode(MAC)} elapsed={elapsed_time():.1f}s"))

    # S5: pause current track, then a NEW track arrives while paused -> resume
    do_reset()
    inject_frame(frame(101, title="S5a"))
    assert played_ok(15), "S5a dispatch"
    inject_frame(frame(None, active=1, paused=1))
    assert wait_for(lambda: player_mode(MAC) == "pause", 8), "S5 pause"
    c0 = log_count("ynison: playing track=202")
    old_item = current_url(MAC)
    inject_frame(frame(202, active=1, paused=1, title="S5b"))
    ok = wait_for(lambda: log_count("DEFERRED (no LMS commands until resume") > 0,
                  10, desc="S5b deferred")
    inject_frame(frame(None, active=1, paused=0))
    ok = ok and wait_for(lambda: log_count("ynison: playing track=202") > c0, 15,
                         desc="S5b dispatched (202)")
    ok = ok and wait_for(lambda: current_url(MAC).startswith("yc://")
                         and player_mode(MAC) == "play", 15, desc="S5 resumed 202")
    ok = ok and current_url(MAC) != old_item and ctl_status()["applied_key"] == "202:0"
    after_ack = log_grep("PROGRESS_REPORT_SENT").split("paused handoff ACK (deferred)")[-1]
    ok = ok and "key=101:0" not in after_ack
    sub.append(("S5 pause -> track change -> resume", ok, f"mode={player_mode(MAC)}"))

    # S6: play, pause, then a foreign source takes over — pause/resume
    # must never be sent to the foreign source
    do_reset()
    inject_frame(frame(300, title="S6"))
    assert played_ok(15), "S6 dispatch"
    inject_frame(frame(None, active=1, paused=1))
    assert wait_for(lambda: player_mode(MAC) == "pause", 8), "S6 pause"
    inject_frame(frame(202, paused=1, prog=26000))
    assert ctl_status()["deferred_key"] == "202:0"
    play_foreign(FOREIGN2)
    ok = own_is("FOREIGN_SOURCE", 10)
    ok = ok and current_url(MAC) == FOREIGN2
    log_mark()
    inject_frame(frame(None, active=1, paused=0))     # resume must NOT touch D
    inject_frame(frame(202, prog=26000))
    time.sleep(3)
    ok = ok and not log_count("LMS_COMMAND") and not log_count("PROGRESS_REPORT_SENT")
    ok = ok and player_mode(MAC) == "play" and current_url(MAC) == FOREIGN2
    ok = ok and log_count("remote resume -> local resume") == 0
    ok = ok and log_count("desired paused reconcile") == 0
    sub.append(("S6 play->pause->source change", ok,
                f"own={own()} url_ok={current_url(MAC) == FOREIGN2}"))

    ok_all = all(ok for _, ok, _ in sub)
    check("T20 pause/resume matrix (6 sequences)", ok_all,
          "; ".join(f"{n}={ok}" for n, ok, _ in sub))


def t21_suppression_precision():
    """T21: точный матчинг собственных broadcast'ов (player+action), без
    глобального окна. Четыре кейса директивы:
      C1 foreign newsong до подтверждения OWNED (CLAIM_PENDING)
      C2 foreign newsong после подтверждения OWNED
      C3 late own newsong после нового внешнего выбора (не перевооружает)
      C4 delayed active=0 после внешнего выбора (не трогает чужой D)
    """
    sub = []

    # C1: foreign source lands while our claim is PENDING — i.e. after our
    # item is already dispatched (queue cleared+loaded) but before the
    # watch confirmed OWNED. Wait for our yc:// item to appear, then let
    # the external play take over inside that window.
    do_reset()
    inject_frame(frame(300, title="C1"))
    assert wait_for(lambda: current_url(MAC).startswith("yc://"), 12, desc="C1 dispatched"), \
        "C1 dispatch never landed"
    inject_event("test_fault", {"hold": 1})
    assert own() == "CLAIM_PENDING", "C1 missed claim"
    play_foreign(FOREIGN)
    ok = own_is("FOREIGN_SOURCE", 12)
    ok = ok and log_count("FOREIGN_NEWSONG") > 0
    sub.append(("C1 foreign newsong during claim", ok, f"own={own()}"))

    # C2: foreign source after ownership confirmed
    do_reset()
    inject_frame(frame(101, title="C2"))
    assert played_ok(15), "C2 dispatch"
    play_foreign(FOREIGN2)
    ok = own_is("FOREIGN_SOURCE", 12)
    ok = ok and log_count("FOREIGN_NEWSONG") > 0
    sub.append(("C2 foreign newsong after OWNED", ok, f"own={own()}"))

    # C3: late own newsong after a new external choice — no re-arm
    do_reset()
    inject_frame(frame(300, title="C3"))
    time.sleep(0.5)                     # our newsong in flight
    play_foreign(FOREIGN)               # external choice wins
    assert own_is("FOREIGN_SOURCE", 12), "C3 takeover"
    log_mark()
    c0 = log_count("ynison: playing track=300")
    time.sleep(3)                       # let any late own newsong land
    st = ctl_status()
    ok = own() in ("FOREIGN_SOURCE", "IDLE") and log_count("ynison: playing track=300") == c0
    ok = ok and not st.get("watch_armed") and st.get("watch_item", "") == ""
    sub.append(("C3 late own newsong harmless", ok,
                f"own={own()} dispatches+{log_count('ynison: playing track=300') - c0}"))

    # C4: delayed active=0 after external choice — D keeps playing
    inject_frame(frame(None, active=0, paused=0))
    time.sleep(2.0)
    ok = current_url(MAC) == FOREIGN and own() in ("IDLE", "FOREIGN_SOURCE")
    sub.append(("C4 delayed active=0 after external choice", ok,
                f"own={own()} url_ok={current_url(MAC) == FOREIGN}"))

    ok_all = all(ok for _, ok, _ in sub)
    check("T21 suppression precision (4 cases)", ok_all,
          "; ".join(f"{n}={ok}" for n, ok, _ in sub))


def t22_progress_report_delivery():
    """T22: цепочка Controller -> IPC -> Helper -> (mock) transport.

    Различаются три стадии: (1) создание отчёта — Controller логирует
    PROGRESS_REPORT_SENT; (2) передача в IPC — helper получает ynison.report
    (на стенде подтверждается событием ynison_report_transport); (3) запись
    в транспорт — REPORT_TRANSPORT с содержимым (paused/progress/duration/
    transport=fixture-mock). Проверяется СОДЕРЖАНИЕ сообщения, а не только
    счётчик. Mock transport НЕ считается подтверждением приёма сервером.
    """
    do_reset()
    inject_frame(frame(300, title="Report"))
    assert played_ok(15), "dispatch"
    ok = wait_for(lambda: log_count("PROGRESS_REPORT_SENT") > 0, 15,
                  desc="first progress report")                       # created
    ok = ok and wait_for(lambda: log_count("helper event: ynison_report_transport") > 0, 10,
                         desc="helper received via IPC")             # IPC
    ok = ok and wait_for(lambda: log_count("REPORT_TRANSPORT") > 0, 10,
                         desc="transport write logged")              # transport
    lines = log_grep("REPORT_TRANSPORT")
    m = re.search(r"REPORT_TRANSPORT paused=(\d) progress_ms=(\d+) duration_ms=(\d+) transport=(\S+)",
                  lines)
    ok = ok and m is not None
    ok = ok and log_count("REPORT_RECEIVED ipc=") > 0 and log_count("REPORT_RESULT .*result=fixture-mock") > 0
    if m:
        paused_ok = m.group(1) == "0"    # playing report: not paused
        prog = int(m.group(2)); dur = int(m.group(3))
        ok = ok and paused_ok            # the paused flag is part of the criterion
        ok = ok and dur == 60000 and 0 <= prog <= 60000
        ok = ok and m.group(4) == "fixture-mock"
        detail = (f"paused={m.group(1)} progress_ms={prog} duration_ms={dur} "
                  f"transport={m.group(4)} paused_ok={paused_ok}")
    else:
        detail = "no REPORT_TRANSPORT line parsed"
    check("T22 report chain content verified (mock transport)", ok,
          f"sent={log_count('PROGRESS_REPORT_SENT')} ipc={log_count('helper event: ynison_report_transport')} "
          f"| {detail}")


def t23_same_track_after_external_takeover():
    """T23: наш B играл -> сторонний A -> новая явная передача того же B:
    B запускается повторно, а старые фоновые кадры не перехватывают A
    и не вызывают лишний re-dispatch поверх подтверждённого OWNED."""
    do_reset()
    inject_frame(frame(300, title="B"))
    assert played_ok(15), "B"
    play_foreign(FOREIGN)                       # внешний A
    assert own_is("FOREIGN_SOURCE", 10), "takeover"
    # A title change is metadata, not a user action. Require device re-selection.
    inject_frame(frame(None, active=0))
    assert current_url(MAC) == FOREIGN and player_mode(MAC) == "play"
    inject_frame(frame(300, title="B again"))   # явная повторная передача B
    assert played_ok(15), "B re-dispatch"
    c0 = log_count("ynison: playing track=300")
    u1 = current_url(MAC)
    # старые фоновые кадры того же B: не должны ни перехватить A,
    # ни вызвать повторный dispatch (OWNED подтверждён)
    inject_frame(frame(300, title="B again", qidx=0, paused=0))
    time.sleep(2.5)
    c1 = log_count("ynison: playing track=300")
    u2 = current_url(MAC)
    ok = u1 == u2 and u2.startswith("yc://") and u2 != FOREIGN and c1 == c0
    check("T23 same B after takeover; stale frames harmless", ok,
          f"url={u2} dispatches+{c1 - c0}")



FOREIGN3 = f"file://{FIX}/t60c.mp3"


def playlist():
    st = jrpc([MAC, ["status", 0, 100, "tags:u"]])
    return [i["url"] for i in st.get("playlist_loop", [])], int(st.get("playlist_cur_index") or 0), st


def t24_queue():
    do_reset()
    try:
        play_foreign(FOREIGN)
        # A jump while the first local stream is still opening can abort
        # that stream (zero-byte GET) and make LMS skip the requested index.
        assert wait_for(lambda: current_url(MAC) == FOREIGN and elapsed_time() > 1, 6,
                        desc="T24 first local stream not yet playing")
        for url in (FOREIGN2, FOREIGN3):
            jrpc([MAC, ["playlist", "add", url]])
        jrpc([MAC, ["playlist", "shuffle", 1]])
        jrpc([MAC, ["playlist", "repeat", 2]])
        assert wait_for(lambda: len(playlist()[0]) == 3 and playlist()[1] == 0, 4,
                        desc="T24 shuffled playlist not loaded")
        jrpc([MAC, ["playlist", "jump", 1]])
        assert wait_for(lambda: playlist()[1] == 1 and elapsed_time() > 2, 10,
                        desc="T24 second local track not progressing"), f"index={playlist()[1]}"
        before, idx, st = playlist()
        assert len(before) == 3 and int(st["playlist shuffle"]) == 1 and int(st["playlist repeat"]) == 2
        inject_frame(frame(300))
        assert played_ok() and len(playlist()[0]) == 1
        s = snap()
        assert s["index"] == 1 and s["item_count"] == 3 and s["time"] >= 2, str(s)
        assert (s["shuffle"], s["repeat"]) == (1, 2)
        inject_frame(frame(None, active=0))
        assert wait_for(lambda: playlist()[:2] == (before, idx) and player_mode(MAC) == "pause", 5)
        _, _, st = playlist()
        assert int(st["playlist shuffle"]) == 1 and int(st["playlist repeat"]) == 2
        assert abs(elapsed_time() - s["time"]) < 0.5
        jrpc([MAC, ["play"]])
        assert wait_for(lambda: current_url(MAC) == before[idx] and elapsed_time() > s["time"] + 1, 8)
        check("T24 ordered queue, index, position, shuffle/repeat, explicit resume", True,
              f"items=3 idx=1 pos={s['time']:.2f}s")
    finally:
        jrpc([MAC, ["playlist", "shuffle", 0]])
        jrpc([MAC, ["playlist", "repeat", 0]])


def t28_foreign_fence():
    do_reset()
    first = frame(300, title="B")
    inject_frame(first)
    assert played_ok()
    play_foreign(FOREIGN)
    assert own_is("FOREIGN_SOURCE")
    log_mark()
    for fr in (first, dict(first, rid="other"), frame(300, paused=1, prog=35000),
               frame(300, title="B again"), frame(202, prog=12000)):
        inject_frame(fr)
    time.sleep(3.3)
    inject_frame(first)
    time.sleep(1)
    assert current_url(MAC) == FOREIGN and own() == "FOREIGN_SOURCE"
    assert not log_count("WATCH_ITEM_ASSIGNED") and not log_count("PROGRESS_REPORT_SENT")
    inject_frame(frame(None, active=0))
    inject_frame(first)
    assert played_ok() and log_count("WATCH_ITEM_ASSIGNED") == 1
    check("T28 only a fresh activation reclaims player", True)


def sqz_starts():
    out = subprocess.check_output(["docker", "exec", "yc-sqz-rt", "grep", "-ac",
                                   "track start sample rate:", "/tmp/sqz-rt.log"])
    return int(out)


def t29_silent_restore():
    for target in (FOREIGN3, None):
        do_reset()
        play_foreign(FOREIGN)
        assert wait_for(lambda: elapsed_time() > 1, 8)
        inject_frame(frame(300))
        assert wait_for(lambda: ctl_status()["state"] == "PLAYING", 12)
        starts = sqz_starts()
        inject_frame(frame(None, active=0))
        assert wait_for(lambda: current_url(MAC) == FOREIGN and player_mode(MAC) == "pause", 3)
        time.sleep(0.5)
        assert starts == sqz_starts(), "hidden playback on restore"
        if target:
            play_foreign(target)
            assert url_is(target)
        else:
            inject_frame(frame(101))
            assert played_ok()
        time.sleep(4.5)
        assert player_mode(MAC) == "play" and elapsed_time() > 0.5
    check("T29 restore: zero decoder starts, no delayed pause", True)


def reports():
    return [tuple(map(int, row)) for row in re.findall(
        r"paused=(\d) progress_ms=(\d+) duration_ms=(\d+)", log_grep("PROGRESS_REPORT_SENT"))]


def seek_evidence(target):
    opened = re.findall(r"bytes=(\d+) range=(\d+)-(\d+)", log_grep("STREAM_OPENED item="))
    if not opened:
        return False
    size, start, end = map(int, opened[-1])
    if not (0 < start < size and abs(start - size * target / 60000) < 100 and end == size - 1):
        return False
    first = elapsed_time()
    time.sleep(1.5)
    last = elapsed_time()
    print(f"    seek target={target} range={start}-{end} position={first:.2f}->{last:.2f}s")
    return target / 1000 - 1 <= first < target / 1000 + 5 and last > first + 0.8


def t25_deferred():
    for mode in ("empty", "play", "pause", "stop"):
        do_reset()
        if mode != "empty":
            play_foreign(FOREIGN)
            assert wait_for(lambda: elapsed_time() > 1, 6)
            if mode == "play":
                jrpc([MAC, ["playlist", "repeat", 1]])  # 60s file; keep playing during the 65s hold
            else:
                jrpc([MAC, [mode, 1]])
            assert player_mode(MAC) == mode
        try:
            hold = frame(101, paused=1, prog=12500)
            inject_frame(hold)
            inject_frame(dict(hold, rid="echo", status_self=True))
            inject_frame({"is_active": 1, "has_status": False})
            inject_frame(dict(hold, rid="repeat"))
            assert reports() == [(1, 12500, 60000)]
            if mode in ("empty", "play"):
                time.sleep(65)
                acks = reports()
                assert len(acks) >= 3 and set(acks) == {(1, 12500, 60000)}, acks
                assert log_count("deferred re-ACK") >= 2 and not log_count("heartbeat")
                print(f"    hold {mode} 65s: {len(acks)} consistent reports")
            assert ctl_status()["state"] == "DEFERRED" and not log_count("LMS_COMMAND")
            assert not log_count("PREPARE_REQUEST") and not log_count("FAILED")
            assert current_url(MAC) == (FOREIGN if mode != "empty" else "")
            assert player_mode(MAC) == ("stop" if mode == "empty" else mode)
            if mode in ("pause", "stop"):
                inject_frame({"is_active": 1, "progress_ms": 0, "paused": True})
                assert reports()[-1] == (1, 0, 60000)
                if mode == "stop":
                    inject_frame({"is_active": 1, "has_queue": True, "paused": False})
                    assert not ctl_status()["deferred_key"] and not log_count("LMS_COMMAND")
                    continue
            else:
                inject_frame({"is_active": 1, "progress_ms": 35000, "paused": True})
            resume = {"is_active": 1, "paused": False, "fixture_delay_ms": 500}
            if mode != "empty":
                resume.update(playable=hold["playable"], queue_index=0)
            inject_frame(resume)
            inject_frame(dict(resume, rid="other"))
            inject_frame(dict(hold, status_self=True, rid="late"))
            assert played_ok(15) and ctl_status()["applied_key"] == "101:0"
            assert log_count("PREPARE_REQUEST key=101:0 duration=60000") == 1
            assert log_count("WATCH_ITEM_ASSIGNED") == 1 and log_count("LMS_COMMAND playlist play") == 1
            if mode != "pause":
                assert seek_evidence(35000) and log_count("post-seek position") == 1
                assert all(p >= 34000 for paused, p, _ in reports() if not paused)
            else:
                assert elapsed_time() < 6 and not log_count("position seek")
        finally:
            jrpc([MAC, ["playlist", "repeat", 0]])
    do_reset()
    inject_frame(frame(300, paused=1, prog=35000))
    try:
        set_prefs(player=BOGUS_MAC)
        inject_frame(frame(None, active=0))
    finally:
        set_prefs(player=MAC)
    action("client_new")
    inject_frame(frame(None))
    assert not ctl_status()["deferred_key"] and not log_count("LMS_COMMAND")
    check("T25 two 65s holds, sparse resume, zero seek, no-client revoke", True)


def t26_prepare_cancel():
    for why in ("inactive", "foreign", "lost", "unbound"):
        do_reset()
        inject_frame(dict(frame(300), fixture_delay_ms=1400))
        assert ctl_status()["state"] == "PREPARING"
        if why == "foreign":
            play_foreign(FOREIGN)
        elif why == "lost":
            inject_event("ynison_connection_lost", {})
        else:
            try:
                if why == "unbound":
                    set_prefs(player=BOGUS_MAC)
                inject_frame(frame(None, active=0))
            finally:
                set_prefs(player=MAC)
        assert wait_for(lambda: log_count("STALE_CALLBACK_DROPPED") == 1, 5)
        assert not log_count("LMS_COMMAND") and not log_count("PROGRESS_REPORT_SENT")
        assert not ctl_status()["preparing_key"] and not snap()["exists"]
        if why == "foreign":
            assert current_url(MAC) == FOREIGN and player_mode(MAC) == "play"
    do_reset()
    inject_frame(dict(frame(300), fixture_delay_ms=3600))
    for i in range(4):
        inject_frame(dict(frame(300), rid=f"copy-{i}"))
    assert played_ok(14) and log_count("PREPARE_REQUEST") == 1
    check("T26 cancelled prepare x4 and 3.6s single-flight", True)


def t27_claim_cancel():
    for why in ("inactive", "foreign", "stop"):
        do_reset()
        inject_frame(frame(300))
        assert url_is_yc()
        inject_event("test_fault", {"hold": 1})
        assert own() == "CLAIM_PENDING" and player_mode(MAC) == "play"
        if why == "foreign":
            play_foreign(FOREIGN2)
            assert url_is(FOREIGN2)
        elif why == "stop":
            jrpc([MAC, ["stop"]])
        if why != "stop":
            inject_frame(frame(None, active=0))
        assert own_is("IDLE") and not snap()["exists"]
        assert not ctl_status()["watch_armed"] and not ctl_status()["opaque_count"]
        time.sleep(1)
        assert not log_count("PROGRESS_REPORT_SENT")
        if why == "foreign":
            assert current_url(MAC) == FOREIGN2 and player_mode(MAC) == "play" and not log_count("LMS_COMMAND stop")
        else:
            assert player_mode(MAC) != "play"
    check("T27 exact item only in CLAIM_PENDING cancellation", True)


def t30_resume_seek():
    do_reset()
    inject_frame(frame(300))
    assert wait_for(lambda: ctl_status()["state"] == "PLAYING", 10)
    inject_frame(dict(frame(300, paused=1, prog=1300), status_version="1"))
    assert wait_for(lambda: player_mode(MAC) == "pause", 5)
    inject_frame(dict(frame(300, paused=1, prog=35000), status_version="2"))
    inject_frame(dict(frame(300, prog=35000), status_version="3"))
    assert wait_for(lambda: player_mode(MAC) == "play" and log_count("post-seek position") == 1, 12)
    assert seek_evidence(35000) and own() == "OWNED"
    inject_frame(dict(frame(300, prog=5000), status_version="4"))
    assert wait_for(lambda: log_count("post-seek position") == 2, 12)
    assert seek_evidence(5000)
    inject_frame(dict(frame(300, prog=35000, paused=1), status_self=True))
    time.sleep(1)
    assert log_count("position seek") == 2 and player_mode(MAC) == "play"
    inject_frame(frame(300, paused=1))
    assert wait_for(lambda: player_mode(MAC) == "pause", 5)
    inject_frame(frame(300))
    assert wait_for(lambda: player_mode(MAC) == "play", 5, step=0.1)
    jrpc([MAC, ["pause", 1]])
    time.sleep(1.3)
    assert own() == "OWNED" and player_mode(MAC) == "pause" and not log_count("stopped by user")
    check("T30 pause/seek/resume, playing seek, echo and user pause", True)


def t31_local_actions():
    do_reset()
    inject_frame(frame(300))
    assert played_ok()
    inject_frame(frame(None, paused=1))
    assert wait_for(lambda: player_mode(MAC) == "pause", 5, step=0.1)
    jrpc([MAC, ["pause", 0]])
    time.sleep(1)
    assert player_mode(MAC) == "play" and own() == "OWNED"
    inject_frame(frame(101))
    assert wait_for(lambda: ctl_status()["applied_key"] == "101:0", 4, step=0.1)
    jrpc([MAC, ["stop"]])
    assert own_is("IDLE") and not snap()["exists"]
    inject_frame(frame(101, prog=8000))
    time.sleep(1)
    assert player_mode(MAC) == "stop" and not ctl_status()["watch_armed"]
    inject_frame(frame(None, active=0))
    inject_frame(frame(202))
    assert played_ok() and ctl_status()["applied_key"] == "202:0"
    check("T31 opposite pause, stop during replacement, new generation", True)


def t32_no_url():
    do_reset()
    inject_frame(frame(300))
    assert url_is_yc()
    inject_event("test_fault", {"empty": 1})
    assert own_is("FOREIGN_SOURCE", 5) and not ctl_status()["watch_armed"]
    assert not log_count("PROGRESS_REPORT_SENT") and not log_count("started item=")
    do_reset()
    inject_frame(frame(300))
    assert wait_for(lambda: ctl_status()["state"] == "PLAYING", 10)
    inject_frame(frame(202, paused=1, prog=24000))
    time.sleep(22)
    assert log_count("deferred re-ACK") or wait_for(lambda: log_count("deferred re-ACK"), 6)
    assert set(reports()[1:]) == {(1, 24000, 60000)}
    play_foreign(FOREIGN2)
    assert own_is("FOREIGN_SOURCE")
    log_mark()
    inject_frame(frame(202))
    inject_frame(frame(None))
    time.sleep(41)
    assert current_url(MAC) == FOREIGN2 and player_mode(MAC) == "play" and elapsed_time() > 35
    assert not log_count("LMS_COMMAND") and not reports() and not ctl_status()["deferred_key"]
    check("T32 missing URL bounded, A silent after B ACK, two heartbeat windows", True)


def t33_stale_snapshot():
    do_reset()
    play_foreign(FOREIGN)
    assert wait_for(lambda: elapsed_time() > 1, 8)
    inject_frame(frame(300))
    assert wait_for(lambda: ctl_status()["state"] == "PLAYING", 10)
    old = snap()["session"]
    jrpc([MAC, ["stop"]])
    assert own_is("IDLE") and not snap()["exists"] and not log_count("ENDED")
    play_foreign(FOREIGN2)
    assert wait_for(lambda: elapsed_time() > 1, 8)
    inject_frame(frame(None, active=0))
    inject_frame(frame(101))
    assert played_ok() and snap()["session"] != old
    inject_frame(frame(None, active=0))
    assert url_is(FOREIGN2) and player_mode(MAC) == "pause" and not snap()["exists"]
    check("T33 manual stop clears snapshot; release restores latest queue", True)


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
    ("T20", t20_pause_resume_matrix),
    ("T21", t21_suppression_precision),
    ("T22", t22_progress_report_delivery),
    ("T23", t23_same_track_after_external_takeover),
    ("T24", t24_queue),
    ("T25", t25_deferred),
    ("T26", t26_prepare_cancel),
    ("T27", t27_claim_cancel),
    ("T28", t28_foreign_fence),
    ("T29", t29_silent_restore),
    ("T30", t30_resume_seek),
    ("T31", t31_local_actions),
    ("T32", t32_no_url),
    ("T33", t33_stale_snapshot),
]


STRESS_TESTS = ["T04", "T05", "T09", "T10", "T14", "T20", "T21", "T23"]
STRESS_ROUNDS = 10


def main():
    global MAC, CURRENT_TEST
    only = sys.argv[1] if len(sys.argv) > 1 else ""
    stress = (only == "--stress")

    # resolve the stand player (prefer the profile player when present)
    players = get_players().get("players_loop") or []
    MAC = None
    for p in players:
        if p.get("name") == WANT_PLAYER:
            MAC = p.get("playerid")
            break
    if not MAC:
        print("FATAL: no player on the stand")
        sys.exit(2)
    print(f"profile={PROFILE} player={MAC} ({WANT_PLAYER})")
    assert ctl_status().get("own"), "not a fixture stand"
    set_prefs(player=MAC)
    # Apply pacing preference. One-shot connection ONLY:
    # Slim::Web::HTTP merges $client->params into every later request on a
    # keep-alive connection, so a reconnect POST here would stick and
    # restart the helper on every subsequent poll (broke T14 takeovers).
    req = urllib.request.Request(LMS + "/plugins/YandexConnect/settings/basic.html",
                                 data=urllib.parse.urlencode(
                                     {"rand": "", "player": MAC, "reconnect": "1"}).encode())
    req.add_header("Connection", "close")
    http_retry(lambda: urllib.request.urlopen(req, timeout=20)).read()
    time.sleep(6)
    assert ctl_status().get("own"), "fixture hook unavailable"
    args = subprocess.check_output(["docker", "exec", "yc-lms", "ps", "-C", "yandex-connect",
                                    "-o", "args="], text=True).splitlines()
    assert len(args) == 1 and "--fixture-manifest" in args[0]
    assert ("--fixture-throttle" in args[0]) == bool(HELPER_THROTTLE), "wrong helper pacing"
    if PROFILE == "rt":
        sink = subprocess.check_output(["docker", "exec", "yc-sqz-rt", "ps", "-C", "pv",
                                        "-o", "args="], text=True)
        assert "-L 352800" in sink, "PCM sink not paced at stereo S32/44100"
    print(f"stand ready, helper mode=fixture throttle={HELPER_THROTTLE}")

    def run_suite(run_label):
        global CURRENT_TEST
        for name, fn in TESTS:
            if stress and name not in STRESS_TESTS:
                continue
            if not stress and only and only.upper() != name:
                continue
            CURRENT_TEST = name if not stress else f"{name}#{run_label}"
            try:
                fn()
            except AssertionError as e:
                check(name + " (setup)", False, str(e))
            except Exception as e:
                check(name + " (error)", False,
                      repr(e)[:150] + " | diag=" + json.dumps(diag_probe()))
        return sum(1 for _, ok, _ in results if ok)

    if stress:
        for rnd in range(1, STRESS_ROUNDS + 1):
            print(f"\n--- stress round {rnd}/{STRESS_ROUNDS} ---")
            run_suite(f"r{rnd}")
    else:
        run_suite("")

    passed = sum(1 for _, ok, _ in results if ok)
    print(f"\n=== RESULT: {passed}/{len(results)} passed ===")
    if FIRST_ERRORS:
        print("FIRST_ERRORS (original, not masked): " + "; ".join(
            f"{t}:{e}" for t, e in FIRST_ERRORS))
    # helper process accumulation check (final regression, directive p.7.6)
    try:
        hc = diag_probe().get("helper_count", "?")
        print(f"helper processes at exit: {hc}")
    except Exception as e:
        print(f"helper count probe failed: {e}")
    expected = len(STRESS_TESTS) * STRESS_ROUNDS if stress else (1 if only else len(TESTS))
    sys.exit(0 if passed == len(results) == expected and not FIRST_ERRORS else 1)


if __name__ == "__main__":
    main()
