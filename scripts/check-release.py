"""Check a built app and previously recorded Parachute results. Never drives the UI."""
import argparse
import hashlib
import json
from pathlib import Path
import statistics
import struct
import sys


def read_report(path, binary_hash):
    record = json.loads(path.read_text())
    if not isinstance(record, dict) or not binary_hash or record.get('executableSHA256') != binary_hash:
        raise ValueError('report belongs to a different or unidentified build')
    return record


def check_desktop(folder, binary_hash):
    cases = ('controls', 'draft', 'voice', 'cancelVoice', 'moved', 'switched', 'takeover', 'drag', 'interruptDrag', 'offline')
    errors = []
    identity = None
    for case in cases:
        try:
            r = read_report(folder / (case + '.json'), binary_hash)
            run = r.get('suite'), r.get('configuredModel')
            if not all(run) or (identity and identity != run):
                raise ValueError('missing or mismatched suite or model')
            identity = run
            if r.get('scenario') != case or r.get('passed') is not True or r.get('error'):
                raise ValueError('test did not pass')
            expected = {'controls': 2, 'voice': 1, 'draft': 1, 'drag': 1, 'interruptDrag': 1}.get(case, 0)
            if r.get('dispatched') != expected or r.get('refused') != int(case in ('moved', 'switched')):
                raise ValueError('unexpected dispatch or refusal count')
            if r.get('providerFailed') is not (case == 'offline'):
                raise ValueError('unexpected provider status')
            takeover = case in ('takeover', 'interruptDrag')
            if r.get('injected') is not takeover or r.get('interrupted') is not takeover:
                raise ValueError('unexpected takeover status')
            if case == 'cancelVoice':
                if r.get('decisions') != 0 or r.get('requested') != 0:
                    raise ValueError('cancelled speech reached the model or requested input')
            elif not 1 <= r.get('decisions', 0) <= (4 if case in ('controls', 'voice', 'draft') else 1):
                raise ValueError('missing or unexpected decision count')
            if expected and not 0 <= r.get('firstToolMs') <= r.get('firstDispatchMs') <= r.get('elapsedMs'):
                raise ValueError('invalid dispatch timing')
            if case == 'voice' and not 0 <= r.get('asrMs') <= r['firstToolMs']:
                raise ValueError('invalid transcription timing')
            check_fixture(case, r.get('signals', []))
            if takeover and r.get('trigger') != 'key':
                raise ValueError('takeover event not independently observed')
        except (TypeError, ValueError, OSError) as error:
            errors.append(f'desktop/{case}: {error}')
    print(f'desktop: {len(cases)-len(errors)}/{len(cases)} passed')
    mic = folder / 'microphone.json'
    if mic.exists():
        try:
            probe = read_report(mic, binary_hash)
            if not identity or probe.get('suite') != identity[0]:
                raise ValueError('microphone report belongs to another suite')
            frames = probe['framesAt16kHz']
            if type(frames) is not int or frames < 3200:
                raise ValueError('insufficient samples')
            print(f'microphone: {frames} frames, capture only')
        except (KeyError, ValueError, OSError) as error:
            errors.append(f'microphone: {error}')
    else:
        print('microphone: not exercised')
    return errors


def check_fixture(case, signals):
    # The helper independently reports checkbox states, volume, draft match/empty,
    # edit and Return counts, and drag status. Validate the actual event order too.
    events = {'moved': ['moved'], 'switched': ['switched'], 'takeover': ['arrow'],
              'drag': ['down', 'dropped'], 'interruptDrag': ['down', 'arrow', 'released']}
    if not isinstance(signals, list) or not signals or signals[:-1] != events.get(case, []):
        raise ValueError('unexpected fixture events')
    state = 'state:0:0:0:false:true:0:0:Waiting'
    if case in ('controls', 'voice'):
        volume = 35 if case == 'controls' else 0
        if signals[-1] in [f'state:1:0:{volume}:false:true:{edits}:0:Waiting' for edits in (0, 1)]:
            return
        raise ValueError('unexpected native control state')
    if case == 'draft':
        state = 'state:0:0:0:true:false:0:0:Waiting'
    if case in ('drag', 'interruptDrag'):
        state = state.replace('Waiting', events[case][-1])
    if signals[-1] != state:
        raise ValueError('unexpected fixture state')


def valid_board(cells):
    return (isinstance(cells, list) and len(cells) == 16 and
            all(type(v) is int and v in (0, 2, 4, 8, 16, 32, 64, 128, 256) for v in cells))


def blocked_on_board(board, suffix):
    # A skipped direction is justified only when every tile is already packed in
    # that direction and no adjacent pair could merge. Only inspect the recorded board.
    rows = [board[i:i+4] for i in range(0, 16, 4)]
    for arrow in set(suffix):
        for line in rows if arrow in 'LR' else zip(*rows):
            if arrow in 'RD':
                line = line[::-1]
            if any(b and a in (0, b) for a, b in zip(line, line[1:])):
                return False
    return bool(suffix)


def audit_game(folder, binary_hash, trials=None):
    r = read_report(folder / 'result.json', binary_hash)
    if not r.get('trial') or (trials is not None and r['trial'] in trials):
        raise ValueError('missing or duplicated game ID')
    if trials is not None:
        trials.add(r['trial'])
    if r.get('cancelled') is not False or not isinstance(r.get('turns'), list) or not 1 <= len(r['turns']) <= 24:
        raise ValueError('missing, interrupted or over-budget game')
    initial = r['initialBoard']
    if not valid_board(initial) or sum(bool(v) for v in initial) != 2 or not set(initial) <= {0, 2, 4}:
        raise ValueError('not a fresh game')
    count = elapsed = 0
    previous = initial
    model = None
    directions = {'up':'U', 'down':'D', 'left':'L', 'right':'R'}
    for turn in r['turns']:
        if not isinstance(turn, dict) or turn.get('model') in (None, '', 'unknown', 'stream interrupted') or not isinstance(turn.get('requested'), list):
            raise ValueError('ambiguous model turn')
        if model and turn['model'] != model:
            raise ValueError('model changed during the game')
        model = turn['model']
        if not turn['requested'] and turn.get('sent') == '' and 'board' not in turn:
            continue  # Plain text caused a retry, with no action or new observation.
        if len(turn['requested']) != 1:
            raise ValueError('expected one key request')
        q = json.loads(turn['requested'][0])
        if not isinstance(q, dict):
            raise ValueError('malformed model request')
        repeat = q.get('repeat', 1)
        if type(repeat) is not int or not 1 <= repeat <= 16 or not isinstance(q.get('combo'), str):
            raise ValueError('invalid arrow request')
        allowed = (''.join(directions[k] for k in q['combo'].split()) * repeat)[:32]
        sent = turn['sent']
        if not allowed or not allowed.startswith(sent):
            raise ValueError('input did not match the model')
        if 'board' not in turn or 'elapsedMs' not in turn:
            raise ValueError('no stable post-action observation')
        board = turn['board']
        if not valid_board(board) or type(turn['elapsedMs']) is not int or turn['elapsedMs'] < elapsed:
            raise ValueError('invalid observation')
        gain = sum(board) - sum(previous)
        if not 0 <= gain <= 4 * len(sent) or (not sent and previous != board) or 256 in previous:
            raise ValueError('inconsistent board progression')
        previous = board
        if turn['blocked'] is True:
            if not blocked_on_board(board, allowed[len(sent):]):
                raise ValueError('skipped arrows were not blocked on the observed board')
        elif sent != allowed and 256 not in board and turn['elapsedMs'] < 20000:
            raise ValueError('unexplained partial batch')
        elapsed = turn['elapsedMs']
        count += len(sent)
    if count != r['keys'] or not count or elapsed != r['lastObservationMs'] or not 0 <= r['firstKeyMs'] <= elapsed:
        raise ValueError('incomplete input or timing record')
    won = 256 in previous and r.get('verifiedMs') == elapsed and elapsed < 20000
    if r.get('passed') is not won:
        raise ValueError('missing or inconsistent outcome evidence')
    if won:
        image = (folder / 'verified.png').read_bytes()
        if not image.startswith(b'\x89PNG\r\n\x1a\n') or hashlib.sha256(image).hexdigest() != r.get('verifiedImageSHA256'):
            raise ValueError('verified screenshot does not match the observed board image')
    return won, elapsed, count


def read_result(folder, editor, binary_hash):
    path = folder / editor
    record = read_report(path / 'result.json', binary_hash)
    if not isinstance(record, dict) or record.get('editor') != editor or type(record.get('variant')) is not bool:
        raise ValueError('unexpected editor or variant')
    if record.get('verdict') != 'passed' or not isinstance(record.get('evidence'), dict) or record['evidence'].get('passed') is not True:
        raise ValueError('independent visual check did not pass')
    for key in ('inputs', 'turns', 'elapsedMs', 'reviews', 'firstInputMs', 'reviewMs', 'setupMs'):
        if type(record.get(key)) is not int or record[key] <= 0:
            raise ValueError('missing or invalid ' + key)
    if not record.get('model') or record['turns'] > 10 or record['inputs'] > 72 or record.get('refusals') != 0:
        raise ValueError('model, input budget or refusal check failed')
    if record['elapsedMs'] > 45000 or record['firstInputMs'] > record['elapsedMs']:
        raise ValueError('invalid timing or time budget exceeded')
    image = (path / 'final.png').read_bytes()
    if hashlib.sha256(image).hexdigest() != record.get('imageSHA256'):
        raise ValueError('final screenshot does not match the reviewed image')
    header = image[:24]
    expected = (1024, 752) if record['variant'] else (1152, 800)
    if len(header) != 24 or not header.startswith(b'\x89PNG\r\n\x1a\n') or struct.unpack('>II', header[16:]) != expected:
        raise ValueError('missing or unexpected final image dimensions')
    return record


def check_results(folders, binary_hash):
    errors = []
    if len({p.resolve() for p in folders}) != len(folders):
        return ['each trial needs a distinct directory']
    models = set()
    trials = set()
    for editor in ('paint', 'excalidraw'):
        rows = []
        for folder in folders:
            try:
                record = read_result(folder, editor, binary_hash)
                if not record.get('trial') or record['trial'] in trials:
                    raise ValueError('missing or duplicated trial ID')
                trials.add(record['trial'])
                models.add(record['model'])
                rows.append(record)
            except (ValueError, TypeError, OSError) as error:
                errors.append(f'{folder.name}/{editor}: {error}')
        for variant in (False, True):
            if sum(r['variant'] == variant for r in rows) < 2:
                errors.append(f'{editor}: need two passing runs with variant={variant}')
        if rows:
            median = statistics.median(r['elapsedMs'] for r in rows)
            print(f'{editor}: {len(rows)}/{len(folders)} passed, median {median:g} ms')
    if len(models) != 1:
        errors.append('use one reported model across trials')
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--desktop', type=Path, help='directory containing the ten desktop trial reports')
    parser.add_argument('--game', action='append', default=[], type=Path, help='2048 trial directory; pass once per run')
    parser.add_argument('trials', nargs='*', type=Path, help='fresh trial directories containing both editor results')
    args = parser.parse_args()
    binary = args.app / 'Contents/MacOS/Parachute'
    if not binary.is_file() or not (args.trials or args.desktop or args.game):
        parser.error('provide an app executable and at least one set of trial results')
    binary_hash = hashlib.sha256(binary.read_bytes()).hexdigest()
    print('Executable SHA-256:', binary_hash)
    errors = check_results(args.trials, binary_hash) if args.trials else []
    if args.desktop:
        errors += check_desktop(args.desktop, binary_hash)
    if args.game:
        wins = keys = 0
        trials = set()
        for folder in args.game:
            try:
                won, ms, count = audit_game(folder, binary_hash, trials)
                wins += int(won)
                keys += count
                if not won:
                    errors.append(f'{folder.name}: no verified 256 within 20 seconds')
            except (ValueError, TypeError, KeyError, OSError) as error:
                errors.append(f'{folder.name}: {error}')
        print(f'2048: {wins}/{len(args.game)} passed; {keys} model-selected arrows audited')
    for error in errors:
        print('FAIL:', error, file=sys.stderr)
    print('Scope: only the supplied functional test reports. Review screenshots and live behavior separately.')
    return int(bool(errors))


if __name__ == '__main__':
    sys.exit(main())
