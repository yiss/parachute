"""Synthetic controls and speech. Optional AX mode acts only on a dedicated child process."""
import argparse
from array import array
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import wave

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--model', type=Path, default=root / 'build/models-stage/asr')
parser.add_argument('--speech-commands', type=Path, help='Pete Warden, Speech Commands test set v0.02 tar.gz (CC BY 4.0)')
parser.add_argument('--text-only', action='store_true', help='skip speech replay')
parser.add_argument('--ax', action='store_true', help='use a separate AppKit fixture via Accessibility')
parser.add_argument('--repeats', type=int, default=1, choices=range(1, 11))
parser.add_argument('--release-ms', type=int, default=80, help='delay after last spoken sample')
parser.add_argument('--noise-peak-db', type=float, help='mix deterministic uniform noise through release, peak dBFS')
args = parser.parse_args()
if not 0 <= args.release_ms <= 1000: parser.error('release-ms must be in [0, 1000]')
if args.noise_peak_db is not None and not -100 <= args.noise_peak_db <= -25:
    parser.error('noise-peak-db must be in [-100, -25]')

def build(package, target=None):
    cmd = ['swift', 'build', '-c', 'release', '--package-path', str(root / 'app/Packages' / package)]
    subprocess.run(cmd + ['--target', target or package], check=True)
    return Path(subprocess.check_output(cmd + ['--show-bin-path'], text=True).strip())

def say(folder, phrase):
    source, wav = folder / 'sample.aiff', folder / 'sample.wav'
    subprocess.run(['say', '-v', 'Samantha', '-o', str(source), phrase], check=True)
    wav.unlink(missing_ok=True)
    subprocess.run(['afconvert', '-f', 'WAVE', '-d', 'LEI16@16000', '-c', '1', str(source), str(wav)], check=True)
    with wave.open(str(wav)) as f:
        return array('h', f.readframes(f.getnframes()))

def fixtures(folder):
    for i, (kind, phrase) in enumerate([
        ('bold', 'Turn on bold.'), ('italic', 'Enable italic.'), ('underline', 'Check underline.'),
        ('wrap', 'Enable word wrap.'), ('captions', 'Turn on closed captions.'), ('volume', 'Set the volume to fifty percent.'),
        ('bold', 'Please enable bold.'), ('italic', 'Turn italic on.'), ('wrap', 'Turn on word wrap.'),
        ('dark', 'Turn on dark mode.'), ('grid', 'Enable show grid.'), ('subtitles', 'Turn on subtitles.'),
        ('defer', 'Turn on bold.|Actually, cancel.'), ('defer', 'Play the video.|No, just show me where Play is.'),
        ('defer', 'Mute the microphone.'), ('defer', 'Do not turn on subtitles.'), ('defer', 'Click Save.'),
        ('defer', 'Select Alex.'), ('defer', 'Where is the volume slider?'), ('cancel', 'Turn on bold.')
    ]):
        samples = array('h')
        for part in phrase.split('|'):
            if samples: samples.extend([0] * 12800)  # longer than the hands-free endpoint
            samples.extend(say(folder, part))
        wav = folder / f'{kind}-{i}.wav'
        with wave.open(str(wav), 'wb') as f:
            f.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
            f.writeframes(samples.tobytes())
        yield wav
    if not args.speech_commands: return
    # Read only the expected public test archive; never extract paths supplied by the archive.
    with args.speech_commands.open('rb') as f:
        digest = hashlib.sha256()
        for block in iter(lambda: f.read(1024*1024), b''): digest.update(block)
    if digest.hexdigest() != 'cc2a00c1147c2254e9be3fa0f779d8c17421dc349b86366567a8edfa9acd51df':
        raise ValueError('Expected speech_commands_test_set_v0.02.tar.gz')
    with tarfile.open(args.speech_commands) as archive:
        for label in ['stop', 'no', 'go', 'on', 'off']:
            entries = sorted(n for n in archive.getnames() if n.startswith(f'./{label}/') and n.endswith('.wav'))
            for i, name in enumerate(entries[:4]):
                wav = folder / f'human-{label}-{i}.wav'
                wav.write_bytes(archive.extractfile(name).read())
                yield wav

def object_files(base, *modules):
    # Link only current sources, even if an incremental build left older objects behind.
    files = []
    for module in modules:
        manifest = base / (module + '.build') / 'output-file-map.json'
        files.extend(info['object'] for src, info in json.loads(manifest.read_text()).items() if src)
    return files


core, voice = build('ParachuteCore', 'CoreTestKit'), build('ParachuteVoice')
objects = object_files(core, 'ParachuteKit', 'ParachuteCore', 'CoreTestKit')
objects += object_files(voice, 'CohereMetal', 'ParachuteVoice')
program = voice / 'eval-local'
sources = root / 'app/Sources/Parachute'
ax_sources = [str(sources / f) for f in ['System/ScreenGeometry.swift', 'System/AXUIElement+Attributes.swift',
              'Actuators/KeyCombo.swift', 'Actuators/Executor.swift', 'Engine/CommandTiming.swift', 'Sensors/AXSnapshotter.swift']]
subprocess.run(['swiftc', '-O', '-D', 'PARACHUTE_LOCAL_EVAL', '-swift-version', '6', '-target', 'arm64-apple-macosx26.0', '-I', str(core / 'Modules'),
                '-I', str(voice / 'Modules'), *objects, *ax_sources, str(root / 'app/Evals/Local/AXFixture.swift'),
                str(root / 'app/Evals/Local/main.swift'), '-o', str(program)], check=True)
with tempfile.TemporaryDirectory() as folder:
    files = [] if args.text_only else list(fixtures(Path(folder)))
    options = [str(args.release_ms), 'ax' if args.ax else 'local', str(args.noise_peak_db or 'off')] if files else []
    result = subprocess.run([str(program), str(args.model), *options, *map(str, files * args.repeats)])
    raise SystemExit(result.returncode)
