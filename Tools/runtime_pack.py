"""Import a privately prepared avp-craft runtime and embed it into an Xcode product."""
import argparse
from dataclasses import dataclass
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import stat
import zipfile
import sys
import tempfile

PROJECT = Path(__file__).resolve().parents[1]
REVISION = "f2e37d355aa472b360bf88f355c8214f40ab5434"
GAME = "26.2"
RELEASE_REVISION = "4de1d2e7499dfb5450ff506b45c466eed8d451fd"
RELEASE_SHA256 = "a085d8af1b2a106ca070c927d813cbeffffdda6c19697d7a14c28259a2d27e91"
PLATFORMS = {"xros": "VISIONOS", "xrsimulator": "VISIONOSSIMULATOR"}
LIBRARIES = """
libminecraft liblwjgl liblwjgl_opengl liblwjgl_stb libopenal libltw libklegl
libklglfw libvloader libopenxr_loader libopus4j librnnoise4j libspeex4j
liblame4j liblwjgl_tinyfd libfreetype
""".split()
ANGLE = ("libEGL", "libGLESv2")
FRAMEWORK_ITEMS = [name + ".dylib" for name in LIBRARIES] + [name + ".framework" for name in ANGLE]
PAYLOAD = "klepton-payload"
NOTICES = "GameRuntimeLicenses"


@dataclass(frozen=True)
class DeviceRelease:
    version: str
    tag: str
    revision: str
    digest: str
    index: str
    libraries: tuple

    @property
    def items(self):
        return [name + ".dylib" for name in self.libraries] + [name + ".framework" for name in ANGLE]


BASE = DeviceRelease(GAME, "1.0.2", RELEASE_REVISION, RELEASE_SHA256, "32", tuple(LIBRARIES))
SECOND = DeviceRelease("26.3", "1.0.3", "ef7b9ff6e8b2af537c171dd7b4d7408b2fe83c07",
                       "ece6db2e0e3cf0c04e542730a3af2279e2ad4bae463967c06c9f081cf40c5f9b", "34",
                       tuple(n for n in LIBRARIES if n != "libklglfw") + ("libklsdl", "libshaderc", "libspirv-cross"))
# The second set of libraries is copied into the flat signed Frameworks
# directory. The game sees the expected original names through runtime aliases.
SECOND_NAMES = {name + ".dylib": f"z3{i:02}.dylib" for i, name in enumerate(SECOND.libraries)}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def remove(path):
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.is_dir():
        shutil.rmtree(path)


def copy(src, dest):
    # APFS clones keep iterative SDK builds from storing duplicate game resources.
    if subprocess.run(["/bin/cp", "-cR", str(src), str(dest)], stderr=subprocess.DEVNULL).returncode:
        remove(dest)
        subprocess.run(["/usr/bin/ditto", str(src), str(dest)], check=True)


def digest_file(path, algorithm="sha256"):
    h = hashlib.new(algorithm)
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def validate_image(path, sdk):
    require(path.is_file() and not path.is_symlink(), f"Missing native binary: {path.name}")
    report = output("xcrun", "vtool", "-arch", "arm64", "-show-build", str(path))
    require(re.search(r"^\s*platform\s+" + PLATFORMS[sdk] + r"\s*$", report, re.M),
            f"{path.name} lacks an arm64 {PLATFORMS[sdk]} slice")


def safe_relative(text):
    path = Path(text)
    require(not path.is_absolute() and ".." not in path.parts and path.parts, "Invalid relative runtime path")
    return path


def check_payload(pack, release):
    payload = pack / PAYLOAD
    root = payload / "root"
    instance = root / ("inst-" + release.version)
    for name in ["tree", "payload-version", "launch.txt", "baked.cp"]:
        require((payload / name).is_file(), f"Missing {PAYLOAD}/{name}")
    require((payload / "tree").read_text().strip() == "vivecraft", "Unexpected payload target")
    require(re.fullmatch(r"[0-9a-f]{64}", (payload / "payload-version").read_text().strip()), "Invalid payload identifier")
    args = [x.strip() for x in (payload / "launch.txt").read_text().splitlines() if x.strip() and not x.startswith("#")]
    expected = {"--version": release.version, "--username": "@USER@", "--accessToken": "0",
                "--uuid": "00000000-0000-0000-0000-000000000000", "--assetsDir": "@ROOT@/inst-" + release.version + "/assets",
                "--gameDir": "@ROOT@/inst-" + release.version + "/fgamedir", "--assetIndex": release.index}
    for key, value in expected.items():
        require(args.count(key) == 1 and args[args.index(key) + 1:args.index(key) + 2] == [value],
                f"Unexpected game version, credential placeholder or path in launch.txt ({key})")
    cp = [safe_relative(p) for p in (payload / "baked.cp").read_text().splitlines() if p and not p.startswith("#")]
    client = Path(f"inst-{release.version}/vanilla/client-{release.version}.jar")
    require(client in cp and (root / client).stat().st_size > 0, "Official Java client missing from baked.cp")
    for entry in cp:
        # This overlay was compiled into libminecraft and deliberately omitted by stage_native.sh.
        if entry != Path(f"inst-{release.version}/bake/classes"):
            require((root / entry).exists(), f"Missing classpath item: {entry.name}")
    require((instance / "fgamedir" / "mods").is_dir(), "Missing game mods")
    assets = instance / "assets"
    objects = json.loads((assets / "indexes" / (release.index + ".json")).read_text())["objects"]
    require(objects, "Empty Minecraft asset index")
    for obj in objects.values():
        sha1 = obj["hash"]
        require(re.fullmatch(r"[a-f0-9]{40}", sha1), "Malformed asset hash")
        file = assets / "objects" / sha1[:2] / sha1
        require(file.is_file() and file.stat().st_size == obj["size"] and digest_file(file, "sha1") == sha1,
                "Minecraft asset missing or corrupt: " + sha1)


def inventory(pack):
    """Hash every packed file and reject additions in the app payload, including private player data."""
    files = {}
    forbidden = {"saves", "servers.dat", "usercache.json", "accounts.json", "launcher_accounts.json",
                 "secrets.json", "msa-refresh.json", "logs", "profiles", "command_history.txt", "screenshots"}
    for group in ("Frameworks", PAYLOAD, NOTICES):
        for path in sorted((pack / group).rglob("*")):
            require(not path.is_symlink(), f"Symlinks are unsupported in {group}")
            if group == PAYLOAD:
                require(path.name.lower() not in forbidden, "Personal game data in runtime pack")
            if path.is_file():
                files[str(path.relative_to(pack))] = digest_file(path)
    return files


def check_native(pack, sdk, release):
    fw = pack / "Frameworks"
    require({p.name for p in fw.iterdir()} == set(release.items), "Incomplete or unexpected runtime libraries")
    for name in release.libraries:
        validate_image(fw / (name + ".dylib"), sdk)
    for name in ANGLE:
        validate_image(fw / (name + ".framework") / name, sdk)
    symbols = output("xcrun", "nm", "-gUj", str(fw / "libminecraft.dylib")).splitlines()
    require("_klmc_main" in symbols or "_run_main" in symbols, "libminecraft has no native game entry point")
    require((pack / NOTICES / "NOTICES.txt").is_file(), "Missing runtime license notices")


def import_pack(checkout, sdk):
    require(output("git", "-C", str(checkout), "rev-parse", "HEAD") == REVISION, f"Expected avp-craft commit {REVISION}")
    vision = checkout / "visionos"
    sources = output("/usr/bin/python3", "-I", str(vision / "targets.py"), "vivecraft", "natives").split()
    host_platform = "xrsim" if sdk == "xrsimulator" else "xros"
    libs = {}
    for item in sources:
        name, relative = item.split("=", 1)
        if name == "libminecraft":
            relative = relative.replace("/out/t8/", "/out/t8-" + GAME + "/")
        libs[name] = checkout / relative.format(sdk=sdk, sim=host_platform)
    require(set(libs) == set(LIBRARIES), "Unexpected native library list in pinned source tree")
    missing = [str(p.relative_to(checkout)) for p in libs.values() if not p.is_file()]
    require(not missing, "Build the pinned native dependencies before importing:\n  " + "\n  ".join(missing))
    base = PROJECT / "RuntimePacks"
    base.mkdir(exist_ok=True)
    dest = base / sdk
    # Upstream stages under visionos/build/native-stage. Serialize imports across both SDKs.
    with (base / ".import.lock").open("a") as lock, tempfile.TemporaryDirectory(dir=base, prefix=".import-") as temp:
        fcntl.flock(lock, fcntl.LOCK_EX)
        pack = Path(temp) / "pack"
        fw = pack / "Frameworks"
        fw.mkdir(parents=True)
        for name, path in libs.items():
            out = fw / (name + ".dylib")
            copy(path, out)
            validate_image(out, sdk)
            out.chmod(out.stat().st_mode | 0o200)
            install_id = "@rpath/" + out.name
            if output("xcrun", "otool", "-D", str(out)).splitlines()[-1].strip() != install_id:
                subprocess.run(["xcrun", "install_name_tool", "-id", install_id, str(out)], check=True)
        for name in ANGLE:
            filename = name + ".framework"
            copy(checkout / "vendor" / "out" / host_platform / filename, fw / filename)
        copy(vision / "Licenses", pack / NOTICES)
        # --local is used by bundle_payload.sh. Its allowlist scrub runs before anything is exported.
        env = dict(os.environ, MCV=GAME, KLEPTON_TARGET="vivecraft", KL_BUNDLE_PAYLOAD="1",
                   KL_MSA_SECRETS="/dev/null", PROJECT_DIR=str(vision), TARGET_BUILD_DIR=str(pack.parent),
                   UNLOCALIZED_RESOURCES_FOLDER_PATH=pack.name)
        subprocess.run(["/bin/bash", str(vision / "bundle_payload.sh")], cwd=vision, env=env, check=True)
        commit_pack(pack, dest, sdk, BASE, {"sourceRevision": REVISION})
    print(f"Imported Minecraft {GAME} for {sdk} into {dest}")


def commit_pack(pack, destination, sdk, release, origin):
    check_payload(pack, release)
    check_native(pack, sdk, release)
    manifest = dict(format=1, game=release.version, platform=sdk, hostRevision=REVISION, files=inventory(pack), **origin)
    (pack / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    backup = pack.parent / "previous"
    if destination.exists():
        require((destination / "manifest.json").is_file() and not destination.is_symlink(),
                "Existing destination is not a managed runtime pack")
        destination.rename(backup)
    try:
        pack.rename(destination)
    except OSError:
        if backup.exists():
            backup.rename(destination)
        raise


def import_release(ipa):
    """Use only game data and required native engines from a digest-pinned local device archive."""
    digest = digest_file(ipa)
    release = next((r for r in (BASE, SECOND) if r.digest == digest), None)
    require(release is not None, "Expected an unmodified upstream vivecraft-visionos 1.0.2 or 1.0.3 device IPA")
    base = PROJECT / "RuntimePacks"
    base.mkdir(exist_ok=True)
    dest = base / ("xros" if release == BASE else "xros-" + release.version)
    with (base / ".import.lock").open("a") as lock, tempfile.TemporaryDirectory(dir=base, prefix=".import-") as temp:
        fcntl.flock(lock, fcntl.LOCK_EX)
        pack = Path(temp) / "pack"
        pack.mkdir()
        with zipfile.ZipFile(ipa) as archive:
            for info in archive.infolist():
                rel = safe_relative(info.filename)
                parts = rel.parts
                if len(parts) < 4 or parts[0] != "Payload" or not parts[1].endswith(".app"):
                    continue
                group, rest = parts[2], parts[3:]
                if group == "Frameworks" and rest[0] in release.items:
                    path = pack / group / Path(*rest)
                elif group == PAYLOAD:
                    path = pack / group / Path(*rest)
                elif group == "Licenses":
                    path = pack / NOTICES / Path(*rest)
                else:
                    continue
                mode = info.external_attr >> 16
                require(not stat.S_ISLNK(mode), "Unexpected symlink in pinned archive")
                if info.is_dir():
                    path.mkdir(parents=True, exist_ok=True)
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(info) as src, path.open("xb") as out:
                    shutil.copyfileobj(src, out, 1024 * 1024)
                path.chmod(0o755 if mode & 0o111 else 0o644)
        # These binaries have an upstream signing envelope. The app build signs
        # each item again with the local team's identity.
        for name in release.items:
            item = pack / "Frameworks" / name
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(item)], check=True)
        if release == SECOND:
            reuse_assets(base / "xros", pack)
        commit_pack(pack, dest, "xros", release, {"sourceRevision": release.revision, "release": release.tag,
                                                  "archiveSHA256": release.digest})
    print(f"Imported pinned Minecraft {release.version} device runtime into {dest}")


def reuse_assets(base, second):
    # Minecraft assets are content-addressed. Share identical, verified objects
    # between the two private packs on the same APFS volume.
    first_objects = base / PAYLOAD / "root" / ("inst-" + BASE.version) / "assets" / "objects"
    second_objects = second / PAYLOAD / "root" / ("inst-" + SECOND.version) / "assets" / "objects"
    if not first_objects.is_dir():
        return
    for obj in second_objects.glob("*/*"):
        original = first_objects / obj.parent.name / obj.name
        if original.is_file() and original.stat().st_size == obj.stat().st_size and digest_file(original, "sha1") == obj.name:
            obj.unlink()
            os.link(original, obj)


def clear_embedded(app):
    # The list is fixed. Other Xcode-embedded Swift and app frameworks stay intact.
    for name in FRAMEWORK_ITEMS + list(SECOND_NAMES.values()):
        remove(app / "Frameworks" / name)
    for name in (PAYLOAD, NOTICES, PAYLOAD + "-26.3", NOTICES + "-26.3", "runtime-26.3.json"):
        remove(app / name)


def verify_pack(pack, sdk, release):
    manifest = json.loads((pack / "manifest.json").read_text())
    require((manifest["format"], manifest["game"], manifest["platform"], manifest["hostRevision"]) ==
            (1, release.version, sdk, REVISION), "Runtime pack does not match this app build")
    from_source = release == BASE and manifest["sourceRevision"] == REVISION
    from_release = sdk == "xros" and (manifest["sourceRevision"], manifest.get("archiveSHA256")) == (release.revision, release.digest)
    require(from_source or from_release, "Unknown runtime provenance")
    check_native(pack, sdk, release)
    require(inventory(pack) == manifest["files"], "Changed or missing runtime files; import again")
    # The import step checked each classpath entry, asset and launch argument.
    # The inventory above verifies those same bytes before embedding.


def image_uuid(binary):
    report = output("xcrun", "dwarfdump", "--uuid", str(binary))
    match = re.search(r"UUID: ([0-9A-Fa-f-]{36}) \(arm64\)", report)
    require(match, f"Missing arm64 UUID: {binary.name}")
    return match.group(1).lower()


def install_names(binary):
    report = output("xcrun", "otool", "-L", str(binary))
    return [line.strip().split(" (compatibility version", 1)[0] for line in report.splitlines()[1:]]


def embed_second(pack, app, identity):
    frameworks = app / "Frameworks"
    for name in ANGLE:
        rel = Path(name + ".framework") / name
        require(image_uuid(pack / "Frameworks" / rel) == image_uuid(frameworks / rel),
                f"Different ANGLE build for Minecraft 26.3: {name}")
    for original, new in SECOND_NAMES.items():
        item = frameworks / new
        copy(pack / "Frameworks" / original, item)
        current_id = output("xcrun", "otool", "-D", str(item)).splitlines()[-1].strip()
        updates = ["-id", "@rpath/" + new]
        for old in install_names(item):
            mapped = SECOND_NAMES.get(Path(old).name)
            if old != current_id and mapped:
                updates += ["-change", old, "@rpath/" + mapped]
        subprocess.run(["xcrun", "install_name_tool", *updates, str(item)], check=True)
        require(all(Path(name).name not in SECOND_NAMES for name in install_names(item)),
                f"Unresolved 26.3 library reference: {original}")
        if identity:
            sign(item, identity)
    copy(pack / PAYLOAD, app / (PAYLOAD + "-26.3"))
    copy(pack / NOTICES, app / (NOTICES + "-26.3"))
    (app / "runtime-26.3.json").write_text(json.dumps(SECOND_NAMES, indent=2, sort_keys=True) + "\n")


def sign(item, identity):
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none", str(item)], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(item)], check=True)


def embed():
    # Import may be replacing a previous committed pack while Xcode builds.
    lock_path = PROJECT / "RuntimePacks" / ".import.lock"
    if lock_path.is_file():
        with lock_path.open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_SH)
            embed_committed()
    else:
        embed_committed()


def embed_committed():
    sdk = os.environ["PLATFORM_NAME"]
    require(sdk in PLATFORMS, "Expected a visionOS platform")
    base = Path(os.environ["TARGET_BUILD_DIR"]).resolve()
    relative = safe_relative(os.environ["UNLOCALIZED_RESOURCES_FOLDER_PATH"])
    app = (base / relative).resolve()
    require(app.suffix == ".app" and base in app.parents and app.is_dir(), "Expected an Xcode application build directory")
    pack = PROJECT / "RuntimePacks" / sdk
    if not pack.exists():
        clear_embedded(app)
        detail = f"缺少 {sdk} 的 Minecraft {GAME} 运行包。请先运行 Tools/import-runtime.sh <已构建的 avp-craft> {sdk}。"
        require(os.environ.get("CONFIGURATION") == "Debug", detail)
        print("warning: " + detail + " 本次 Debug 构建可浏览版本库；游玩需要与目标平台匹配的本机运行包。")
        return
    verify_pack(pack, sdk, BASE)
    secondary = pack.parent / (sdk + "-26.3")
    if secondary.exists():
        verify_pack(secondary, sdk, SECOND)
    signing = os.environ.get("CODE_SIGNING_ALLOWED", "YES") != "NO"
    identity = os.environ.get("EXPANDED_CODE_SIGN_IDENTITY", "") or ("-" if sdk == "xrsimulator" else "")
    if signing:
        require(bool(identity), "Xcode did not provide a signing identity for this device build")
    clear_embedded(app)
    fw = app / "Frameworks"
    fw.mkdir(exist_ok=True)
    for name in FRAMEWORK_ITEMS:
        item = fw / name
        copy(pack / "Frameworks" / name, item)
        if signing:
            sign(item, identity)
    for name in (PAYLOAD, NOTICES):
        copy(pack / name, app / name)
    print(f"Embedded Minecraft {GAME} for {sdk}")
    if secondary.exists():
        embed_second(secondary, app, identity if signing else None)
        print(f"Embedded Minecraft {SECOND.version} for {sdk}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    importer = commands.add_parser("import")
    importer.add_argument("checkout", type=Path)
    importer.add_argument("sdk", choices=PLATFORMS)
    release = commands.add_parser("import-release")
    release.add_argument("ipa", type=Path)
    commands.add_parser("embed")
    args = parser.parse_args()
    if args.action == "import":
        import_pack(args.checkout.resolve(), args.sdk)
    elif args.action == "import-release":
        import_release(args.ipa.resolve())
    else:
        embed()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        print("error: " + str(error), file=sys.stderr)
        sys.exit(1)
