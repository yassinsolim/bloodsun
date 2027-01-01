#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["cryptography"]
# ///
"""Pairs with a host, streams from it with Moonlight's core library, and checks what arrives.

By default it starts its own Blood Sun on spare ports with a throwaway folder. `--host` tests a
running host instead, such as Sunshine. Needs a checkout of moonlight-common-c, with submodules, in
$MOONLIGHT_COMMON.
"""
import argparse, array, cmath, concurrent.futures, ctypes, datetime, hashlib, http.client, math, os, pathlib, re, secrets, shutil, signal, socket, ssl, statistics, subprocess, sys, tempfile, threading, time, wave
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.x509.oid import NameOID

class Point(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


class Rect(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double), ("width", ctypes.c_double), ("height", ctypes.c_double)]


QUARTZ = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
QUARTZ.CGEventCreate.restype = ctypes.c_void_p
QUARTZ.CGEventGetLocation.argtypes, QUARTZ.CGEventGetLocation.restype = [ctypes.c_void_p], Point
QUARTZ.CGEventSourceCounterForEventType.restype = ctypes.c_uint32
QUARTZ.CGWarpMouseCursorPosition.argtypes = [Point]
QUARTZ.CGEventSourceKeyState.argtypes, QUARTZ.CGEventSourceKeyState.restype = [ctypes.c_int32, ctypes.c_uint16], ctypes.c_bool
QUARTZ.CGEventCreateKeyboardEvent.argtypes, QUARTZ.CGEventCreateKeyboardEvent.restype = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool], ctypes.c_void_p
QUARTZ.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
QUARTZ.CGDisplayBounds.argtypes, QUARTZ.CGDisplayBounds.restype = [ctypes.c_uint32], Rect

HERE = pathlib.Path(__file__).resolve().parent
BUILD = pathlib.Path(tempfile.gettempdir()) / "bloodsun-e2e"


def build():
    source = os.environ.get("MOONLIGHT_COMMON") or sys.exit("Set MOONLIGHT_COMMON to a checkout of moonlight-common-c")
    BUILD.mkdir(exist_ok=True)
    lib = BUILD / "core"
    if not (lib / "libmoonlight-common-c.a").exists():
        subprocess.run(["cmake", "-S", source, "-B", lib, "-DBUILD_SHARED_LIBS=OFF", "-DCMAKE_BUILD_TYPE=Release"], check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["cmake", "--build", lib, "-j"], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["clang", "-O2", "-w", HERE / "client.c", f"-I{source}/src", "-I/opt/homebrew/include", "-L/opt/homebrew/lib",
                    lib / "libmoonlight-common-c.a", lib / "enet/libenet.a", "-lcrypto", "-lssl", "-lopus", "-lexpat", "-o", BUILD / "client"], check=True)
    subprocess.run(["clang", "-O2", "-w", "-fobjc-arc", HERE / "clock.m", "-framework", "AppKit", "-framework", "QuartzCore", "-o", BUILD / "clock"], check=True)


class Client:
    """The part of Moonlight that isn't in its core library: certificates, pairing and launching."""

    def __init__(self, host, port, folder):
        self.host, self.port = host, port
        self.pem = folder / "client.pem"
        if self.pem.exists():
            data = self.pem.read_bytes()
            self.key = serialization.load_pem_private_key(data, None)
            self.cert = x509.load_pem_x509_certificate(data)
        else:
            self.key = rsa.generate_private_key(65537, 2048)
            name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "NVIDIA GameStream Client")])
            now = datetime.datetime.now(datetime.UTC)
            self.cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(self.key.public_key())
                         .serial_number(1).not_valid_before(now - datetime.timedelta(1)).not_valid_after(now + datetime.timedelta(3650)).sign(self.key, hashes.SHA256()))
            self.pem.write_bytes(self.key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption())
                                 + self.cert.public_bytes(serialization.Encoding.PEM))

    def get(self, path, secure=False, timeout=130, **query):
        if secure:
            context = ssl._create_unverified_context()
            context.load_cert_chain(self.pem)
            link = http.client.HTTPSConnection(self.host, self.port - 5, timeout=timeout, context=context)
        else:
            link = http.client.HTTPConnection(self.host, self.port, timeout=timeout)
        query = {"uniqueid": "0123456789ABCDEF", "uuid": secrets.token_hex(16), **query}
        link.request("GET", f"/{path}?" + "&".join(f"{k}={v}" for k, v in query.items()))
        return link.getresponse().read().decode()

    def pair(self, pin, give_pin):
        """Returns whether the host accepted the PIN. `give_pin` types it in on the host."""
        salt = secrets.token_bytes(16)
        cipher = Cipher(algorithms.AES(hashlib.sha256(salt + pin.encode()).digest()[:16]), modes.ECB())
        seal = lambda data: (lambda e: e.update(data) + e.finalize())(cipher.encryptor())
        unseal = lambda data: (lambda d: d.update(data) + d.finalize())(cipher.decryptor())
        threading.Timer(1.0, give_pin).start()
        cert_pem = self.cert.public_bytes(serialization.Encoding.PEM)
        page = self.get("pair", devicename="roth", updateState=1, phrase="getservercert", salt=salt.hex(), clientcert=cert_pem.hex())
        if field(page, "paired") != "1":
            return False
        server = x509.load_pem_x509_certificate(bytes.fromhex(field(page, "plaincert")))
        challenge = secrets.token_bytes(16)
        page = self.get("pair", devicename="roth", updateState=1, clientchallenge=seal(challenge).hex())
        answer = unseal(bytes.fromhex(field(page, "challengeresponse")))
        server_hash, server_challenge = answer[:32], answer[32:48]
        secret = secrets.token_bytes(16)
        mine = hashlib.sha256(server_challenge + self.cert.signature + secret).digest()
        page = self.get("pair", devicename="roth", updateState=1, serverchallengeresp=seal(mine).hex())
        proof = bytes.fromhex(field(page, "pairingsecret"))
        server.public_key().verify(proof[16:], proof[:16], padding.PKCS1v15(), hashes.SHA256())
        knows_pin = hashlib.sha256(challenge + server.signature + proof[:16]).digest() == server_hash
        signature = self.key.sign(secret, padding.PKCS1v15(), hashes.SHA256())
        page = self.get("pair", devicename="roth", updateState=1, clientpairingsecret=(secret + signature).hex())
        if field(page, "paired") != "1":
            return False
        assert knows_pin, "the host didn't prove that it knows the PIN"
        return field(self.get("pair", secure=True, devicename="roth", updateState=1, phrase="pairchallenge"), "paired") == "1"

    def stream(self, folder, width, height, fps, kbps, seconds, app="Mirror", quiet=False, **env):
        info = self.get("serverinfo", secure=True)
        apps = dict(re.findall(r"<AppTitle>(.*?)</AppTitle>\s*<ID>(\d+)</ID>", self.get("applist", secure=True)))
        key, key_id = secrets.token_hex(16), secrets.randbelow(2**31)
        verb = "resume" if field(info, "currentgame") != "0" else "launch"
        page = self.get(verb, secure=True, appid=apps.get(app) or next(iter(apps.values())), mode=f"{width}x{height}x{fps}", additionalStates=1, sops=0, rikey=key,
                        rikeyid=key_id, localAudioPlayMode=0 if quiet else 1, surroundAudioInfo=196610, corever=1)
        url = field(page, "sessionUrl0")
        assert url, page
        folder.mkdir(exist_ok=True)
        run = subprocess.run([BUILD / "client", self.host, url, field(info, "ServerCodecModeSupport"), key, str(key_id),
                              *map(str, (width, height, fps, kbps, seconds)), folder], env={**os.environ, **env}, capture_output=True, text=True)
        return run.stdout


def usage(pid):
    """CPU seconds used so far, and megabytes of memory."""
    minutes, rss = subprocess.run(["ps", "-o", "cputime=,rss=", "-p", str(pid)], capture_output=True, text=True).stdout.split()
    cpu = 0.0
    for part in minutes.split(":"):
        cpu = cpu * 60 + float(part)
    return cpu, int(rss) / 1024


def cursor():
    return QUARTZ.CGEventGetLocation(QUARTZ.CGEventCreate(None))


def screens():
    """Each screen's number, place, size, and which screen it mirrors."""
    ids, count = (ctypes.c_uint32 * 16)(), ctypes.c_uint32()
    QUARTZ.CGGetOnlineDisplayList(16, ids, ctypes.byref(count))
    boxes = [(i, QUARTZ.CGDisplayBounds(i)) for i in ids[: count.value]]
    return sorted((i, b.x, b.y, b.width, b.height, QUARTZ.CGDisplayMirrorsDisplay(i)) for i, b in boxes)


class Desk:
    """Watches this Mac's mouse and key presses."""

    def __init__(self):
        self.xs, self.keys, self.on = [], self.count(), True
        self.thread = threading.Thread(target=self.watch)
        self.thread.start()

    def count(self):
        return QUARTZ.CGEventSourceCounterForEventType(1, 10)  # key presses that the HID system saw

    def watch(self):
        while self.on:
            self.xs.append(cursor().x)
            time.sleep(0.02)

    def stop(self):
        self.on = False
        self.thread.join()
        return f"mouse went {max(self.xs) - self.xs[0]:.0f} points right and came back to {self.xs[-1] - self.xs[0]:+.0f}, key presses {self.count() - self.keys}"


def make_tone(folder, seconds):
    with wave.open(str(folder / "tone.wav"), "wb") as w:
        w.setparams((1, 2, 48000, 0, "NONE", ""))
        w.writeframes(array.array("h", [int(16000 * math.sin(2 * math.pi * 440 * n / 48000)) for n in range(48000 * seconds)]).tobytes())
    return folder / "tone.wav"


def loudest(folder, channels=2):
    """The strongest frequency in the recorded sound, and its level in dB."""
    rate, size = 48000, 4800
    data = array.array("h", (folder / "sound.pcm").read_bytes())[::channels]
    part = data[len(data) // 2:][:size]
    assert len(part) == size, "the client got no sound"
    power = lambda f: abs(sum(v * cmath.exp(-2j * cmath.pi * f * n / rate) for n, v in enumerate(part))) / (size / 2)
    best = max(range(100, 2000, 10), key=power)
    return best, 20 * math.log10(max(power(best), 1e-9) / 32768)


def check_tone(folder, channels=2):
    """The client has to hear the tone from `make_tone`, which plays at about -40 dB."""
    tone, level = loudest(folder, channels)
    assert tone == 440 and level > -50, f"the client didn't hear the tone: strongest is {tone} Hz at {level:.0f} dB"
    return f"heard the {tone} Hz tone at {level:.0f} dB"


class Muted:
    """Whether macOS is silencing one program, by its sound system's log."""

    def __init__(self, name):
        self.name, self.since = name, time.strftime("%Y-%m-%d %H:%M:%S")

    def __bool__(self):
        lines = subprocess.run(["/usr/bin/log", "show", "--start", self.since, "--style", "compact", "--info", "--debug", "--predicate",
                                'process == "coreaudiod" AND eventMessage CONTAINS "Muter: Process"'], capture_output=True, text=True).stdout.splitlines()
        mine = [line for line in lines if f"Process {self.name} " in line]
        return bool(mine) and "AddMuter" in mine[-1]


def field(page, name):
    found = re.search(rf"<{name}>([^<]*)</{name}>", page)
    return found.group(1) if found else ""


def read_clock(folder, codec, width, height, screen):
    """The delay in milliseconds for each frame that shows the clock."""
    scale = min(width / screen[0], height / screen[1])
    left, bottom = (width - screen[0] * scale) / 2, height - (height - screen[1] * scale) / 2
    y = int(bottom - 8 * scale)
    raw = subprocess.run(["ffmpeg", "-v", "error", "-f", codec, "-i", folder / "video.bin", "-vf", f"crop={width}:2:0:{y & ~1}", "-fps_mode", "passthrough",
                          "-f", "rawvideo", "-pix_fmt", "gray", "-"], capture_output=True)
    errors = raw.stderr.decode().strip()
    rows = [line.split(",") for line in (folder / "frames.csv").read_text().splitlines()]
    delays, shown = [], []
    for i, row in enumerate(rows[:len(raw.stdout) // (width * 2)]):
        line = raw.stdout[i * width * 2:][:width]
        cells = [line[int(left + (c + 0.5) * 8 * scale)] for c in range(26)]
        if cells[0] < 150 or cells[1] > 100 or any(100 < c < 150 for c in cells):
            continue
        drawn = sum((c > 125) << (23 - n) for n, c in enumerate(cells[2:]))
        shown.append(drawn)
        delays.append((int(row[3]) / 1e6 - drawn) % 2**24)
    return delays, len(set(shown)), len(raw.stdout) // (width * 2), errors


def report(name, out, folder, codec, size, seconds, screen):
    rows = [list(map(int, line.split(","))) for line in (folder / "frames.csv").read_text().splitlines()]
    delays, distinct, decoded, errors = read_clock(folder, codec, *size, screen)
    delays = [d for d in delays if d < 1000][30:]
    host = [r[4] / 10 for r in rows[30:]]
    kbps = sum(r[2] for r in rows) * 8 / 1000 / seconds
    print(f"== {name}\n{out.strip()}")
    print(f"frames={len(rows)} decoded={decoded} keyframes={sum(r[1] for r in rows)} distinct={distinct / seconds:.1f}/s video={kbps / 1000:.1f} Mbit/s")
    if delays:
        q = statistics.quantiles(delays, n=100)
        print(f"drawn to arrived: median {statistics.median(delays):.1f} ms, 95% {q[94]:.1f} ms, 99% {q[98]:.1f} ms")
    if host:
        print(f"captured to sent: median {statistics.median(host):.1f} ms, 95% {statistics.quantiles(host, n=20)[18]:.1f} ms")
    if errors:
        print("decoder errors:", errors.splitlines()[:3], len(errors.splitlines()))
    return len(rows), decoded, errors, distinct


def check_endings(client, folder, server, keys):
    small = (1280, 720, 60, 10000)
    busy = lambda: field(client.get("serverinfo", secure=True), "currentgame") != "0"
    assert not busy(), "the session outlived its client"

    f13 = 0x69
    held = lambda: QUARTZ.CGEventSourceKeyState(1, f13)
    client.stream(folder / "vanish", *small, 2, VANISH="1", **({"HOLD": "1"} if keys else {}))
    gone = time.monotonic()
    assert held() == keys, "the client's key press didn't arrive"
    assert busy(), "the session ended before the client could come back"
    while busy():
        assert time.monotonic() - gone < 15, "the host never noticed that the client was gone"
        time.sleep(0.5)
    print(f"== a client that vanished was noticed after {time.monotonic() - gone:.0f} s")
    if keys:
        time.sleep(0.5)
        stuck = held()
        if stuck:
            QUARTZ.CGEventPost(0, QUARTZ.CGEventCreateKeyboardEvent(None, f13, False))
        assert not stuck, "the key it held stayed down"
        print("== the key it held was let go")

    first = {}
    thread = threading.Thread(target=lambda: first.update(out=client.stream(folder / "first", *small, 10)))
    thread.start()
    time.sleep(3)
    second = client.stream(folder / "second", *small, 3)
    thread.join()
    assert "ended=1 code=0" in first["out"], first["out"]
    assert "ended=0" in second and len((folder / "second/frames.csv").read_text().splitlines()) > 50, second
    print("== a second client took over, and the first was told that its session ended")

    before = usage(server.pid)[1]
    for _ in range(12):
        assert "ended=0" in client.stream(folder / "again", *small, 1)
    print(f"== 12 more sessions: {before:.0f} MB before, {usage(server.pid)[1]:.0f} MB after")

    last = {}
    thread = threading.Thread(target=lambda: last.update(out=client.stream(folder / "last", *small, 10)))
    thread.start()
    time.sleep(3)
    server.send_signal(signal.SIGINT)
    assert server.wait(5) == 0, "Ctrl-C didn't stop the host cleanly"
    thread.join()
    assert "ended=1 code=0" in last["out"], last["out"]
    print("== Ctrl-C ended the stream, and the client was told")


def check_quiet(client, folder, start):
    """When Moonlight asks for it, the speakers are silent for as long as the stream lasts, and the client still gets the sound."""
    small, name = (1280, 720, 60, 10000), f"bstone{os.getpid()}"
    player = shutil.copy("/usr/bin/afplay", folder / name)
    subprocess.run(["codesign", "-f", "-s", "-", player], check=True, capture_output=True)
    server = start()
    tone = subprocess.Popen([player, "-v", "0.02", make_tone(folder, 60)])
    muted = Muted(name)
    # Unlike a plain thread, this passes on what went wrong in the client.
    pool = concurrent.futures.ThreadPoolExecutor(1)
    during = lambda name, quiet: pool.submit(client.stream, folder / name, *small, 5, quiet=quiet)
    try:
        for name, quiet in (("sound-loud", False), ("sound-quiet", True)):
            shutil.rmtree(folder / name, ignore_errors=True)
            stream = during(name, quiet)
            time.sleep(3)
            assert bool(muted) == quiet, f"the speakers were {'still playing' if quiet else 'silenced without being asked'}"
            out = stream.result()
            assert "ended=0" in out, out
            print("==", "quiet:" if quiet else "not quiet:", check_tone(folder / name))
        assert not muted, "the speakers stayed silent after the stream"
        stream = during("sound-crash", True)
        time.sleep(3)
        assert muted, "the speakers were still playing"
        server.kill()
        time.sleep(1)
        assert not muted, "the speakers stayed silent after a crash"
        stream.result()
        print("== the speakers were silent during the stream, and came back after it and after the host was killed")
    finally:
        tone.terminate()
        server.kill()


def check_recovery(client, folder, server):
    """A stream goes on when macOS stops the capture, as it does when the display goes off."""
    size, home = (1920, 1080), screens()[0][3:5]
    breaks = {
        "macOS's recording service died": ("Mirror", ["killall", "-9", "replayd"]),
        "the screen being captured went away": ("Desktop", ["pkill", "-9", "-P", str(server.pid)]),
    }
    for name, (app, command) in breaks.items():
        clock = subprocess.Popen([BUILD / "clock", "24", "16"], stdout=subprocess.PIPE, text=True)
        clock.stdout.readline()
        threading.Timer(5, lambda: subprocess.run(command, check=True)).start()
        out = client.stream(folder / "recovery", *size, 60, 20000, 14, app=app)
        clock.terminate()
        # The Mac's own screen has another shape than the virtual one, so only the clock on the former is readable here.
        count, decoded, errors, distinct = report(name, out, folder / "recovery", "hevc", size, 14, home)
        assert "ended=0" in out, "the stream ended"
        assert decoded == count and not errors, "the video is damaged"
        rows = [line.split(",") for line in (folder / "recovery/frames.csv").read_text().splitlines()]
        end = int(rows[-1][3])
        late = sum(int(row[3]) > end - 3e9 for row in rows)
        assert late > 3 * 40, f"the picture stayed frozen: {late} pictures in the last 3 s"
        print(f"== {name}, and the stream went on")
        time.sleep(1)


def check_desktop(client, folder, start, place):
    """"Desktop" gives the client a screen in its own shape, and everything goes back afterwards."""
    size, desktop, before = (2796, 1290), (1398, 645), screens()

    def back(when):
        begun = time.monotonic()
        while screens() != before:
            assert time.monotonic() - begun < 5, f"the screens didn't go back after {when}"
            time.sleep(0.02)
        return time.monotonic() - begun

    server = start()
    clock = subprocess.Popen([BUILD / "clock", "40", "16"], stdout=subprocess.PIPE)
    try:
        home, seen, streaming = cursor(), [], True
        watch = threading.Thread(target=lambda: [(seen.append(cursor()), time.sleep(0.01)) for _ in iter(lambda: streaming, False)])
        watch.start()
        out = client.stream(folder / "desktop", *size, 60, 40000, 8, app="Desktop", **({"PLACE": "1"} if place else {}))
        after_stream, streaming = back("the stream"), False
        watch.join()
        # The clock is only readable in the corner if the desktop fills the picture exactly.
        count, decoded, errors, distinct = report("Desktop in an iPhone's shape", out, folder / "desktop", "hevc", size, 8, desktop)
        assert decoded == count and not errors, "the video is damaged"
        assert distinct > 8 * 30, "the desktop doesn't fill the picture"
        if place:
            QUARTZ.CGWarpMouseCursorPosition(home)
            x, y = desktop[0] * 3 / 4, desktop[1] / 4
            off = min(math.hypot(p.x - x, p.y - y) for p in seen)
            assert off < 2, f"the mouse missed by {off:.0f} points"
            print(f"mouse landed {off:.1f} points from where it was put")

        thread = threading.Thread(target=client.stream, args=(folder / "crash", *size, 60, 20000, 10), kwargs={"app": "Desktop"})
        thread.start()
        begun = time.monotonic()
        while screens() == before:
            assert time.monotonic() - begun < 8, "the second stream didn't get a screen"
            time.sleep(0.02)
        time.sleep(1.5)
        server.kill()
        server.wait()
        after_crash = back("a crash")
        thread.join()
        print(f"== the screens went back {after_stream:.1f} s after the stream, and {after_crash:.1f} s after the host was killed")
    finally:
        clock.terminate()
        server.kill()


def main():
    options = argparse.ArgumentParser()
    options.add_argument("--binary", default="./bloodsun")
    options.add_argument("--host", help="test this running host, HOST:PORT")
    options.add_argument("--folder", type=pathlib.Path, help="keep the client's certificate and the recordings here")
    options.add_argument("--pid", type=int, help="the running host's process, to measure its CPU use")
    options.add_argument("--seconds", type=int, default=8)
    options.add_argument("--only", help="run just this stream, Recovery, Endings, Desktop or Quiet")
    options.add_argument("--input", action="store_true", help="also move the mouse and press F13")
    options.add_argument("--sound", action="store_true", help="also play a quiet 440 Hz tone, look for it, and check that the speakers can be silenced")
    o = options.parse_args()
    build()
    folder = o.folder or pathlib.Path(tempfile.mkdtemp())
    folder.mkdir(exist_ok=True)
    server = None
    # From 49152 on, macOS gives ports to other programs for their outgoing connections.
    host, port = "127.0.0.1", 46989
    if o.host:
        host, port = o.host.split(":")[0], int(o.host.split(":")[1])
    else:
        env = {**os.environ, "BLOODSUN_HOME": str(folder / "home"), "BLOODSUN_PORT": str(port), "BLOODSUN_NAME": "Blood Sun test"}
        shutil.rmtree(folder / "home", ignore_errors=True)
        log = open(folder / "server.log", "w")

        def start():
            process = subprocess.Popen([o.binary], env=env, stdout=log, stderr=log)
            begun = time.monotonic()
            for needed in (port, port - 5, port + 21):
                while True:
                    try:
                        socket.create_connection((host, needed), timeout=1).close()
                        break
                    except OSError:
                        if process.poll() is not None or time.monotonic() - begun > 10:
                            process.kill()
                            sys.exit("the host didn't start: " + (folder / "server.log").read_text())
                        time.sleep(0.05)
            return process

        server = start()
    try:
        client = Client(host, port, folder)
        if server:
            stranger = client.get("launch", secure=True, appid=1)
            assert 'status_code="401"' in stranger, stranger
            assert "404" in client.get("launch", appid=1)
            give = lambda pin: lambda: subprocess.run([o.binary, "pin", pin, "Test client"], env=env, check=True)
            assert not client.pair("1234", give("4321")), "a wrong PIN was accepted"
            assert 'status_code="401"' in client.get("applist", secure=True), "a failed pairing let the client in"
            assert client.pair("1234", give("1234")), "the right PIN was refused"
            print("pairing ok")
        streams = {
            "HEVC 1080p60": ((1920, 1080, 60, 20000), "hevc", {}),
            "H.264 1080p60": ((1920, 1080, 60, 20000), "h264", {"H264": "1"}),
            "HEVC 4K60 at 80 Mbit/s": ((3840, 2160, 60, 80000), "hevc", {}),
            "HEVC 1080p120": ((1920, 1080, 120, 40000), "hevc", {}),
            "HEVC 4K60 at 150 Mbit/s, noise": ((3840, 2160, 60, 150000), "hevc", {}),
            "HEVC 1080p60 with 5% loss, noise": ((1920, 1080, 60, 20000), "hevc", {"LOSS": "5"}),
            "HEVC, unencrypted, 5.1": ((1920, 1080, 60, 20000), "hevc", {"PLAIN": "1", "SURROUND": "1"}),
        }
        for name, (settings, codec, extra) in streams.items():
            if o.only and o.only != name:
                continue
            clock = subprocess.Popen([BUILD / "clock", str(o.seconds + 6), "300" if "noise" in name else "16"], stdout=subprocess.PIPE, text=True)
            screen = tuple(map(float, clock.stdout.readline().split()))
            if o.input:
                extra = {**extra, "INPUT": "1"}
            pid = server.pid if server else o.pid
            before = usage(pid) if pid else None
            desk = Desk() if o.input else None
            if o.sound:
                tone = subprocess.Popen(["afplay", "-v", "0.02", make_tone(folder, o.seconds)])
            out = client.stream(folder / re.sub(r"\W+", "-", name), *settings, o.seconds, **extra)
            clock.terminate()
            if pid:
                after = usage(pid)
                out += f"host: {(after[0] - before[0]) / o.seconds * 100:.1f}% of a core, {after[1]:.0f} MB"
            if desk:
                out += "\n" + desk.stop()
            if o.sound:
                tone.terminate()
                out += "\n" + check_tone(folder / re.sub(r"\W+", "-", name), 6 if "SURROUND" in extra else 2)
            count, decoded, errors, _ = report(name, out, folder / re.sub(r"\W+", "-", name), codec, settings[:2], o.seconds, screen)
            if server:
                assert count > o.seconds * 10, "too few frames"
                if "loss" not in name:
                    assert decoded == count and not errors, "the video is damaged"
            time.sleep(1)
        if server and o.only in (None, "Recovery"):
            check_recovery(client, folder, server)
        if server and o.only in (None, "Endings"):
            check_endings(client, folder, server, o.input)
        if server and o.only in (None, "Desktop"):
            server.terminate()
            server.wait()
            check_desktop(client, folder, start, o.input)
        if server and o.sound and o.only in (None, "Quiet"):
            server.terminate()
            server.wait()
            check_quiet(client, folder, start)
    finally:
        if server:
            server.terminate()
            print("== server log\n" + (folder / "server.log").read_text())


main()
