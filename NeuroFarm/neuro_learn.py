"""NeuroFarm: your recordings -> your profile; and the check of the bot against you.

Reads Library\\NeuroFarm\\data\\<char>_*.jsonl (you, written by neuro_rec.txt) and writes profile_<char>.txt next to this
file: your own pauses and clicks as plain lists of numbers. neuro_farm.txt draws every pause / click from these lists, so
the bot keeps your timing (no formula, no "normal curve" - your real values).

    python neuro_learn.py                 # a profile for every character found in data\\
    python neuro_learn.py CuCbKu          # one character
    python neuro_learn.py --check CuCbKu  # you (data\\) next to the bot (data_bot\\, written by neuro_farm.txt)

Only the Python standard library.
"""
import glob
import json
import math
import os
import re
import sys
import time
from collections import Counter, defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, 'data')
DATA_BOT = os.path.join(HERE, 'data_bot')
SNAP_LATE = 130          # a death / a cast end is seen on the next snapshot (every ~265 ms): on average this late
ACTS = ('move', 'action', 'skill', 'attack', 'useact', 'item', 'bypass', 'cancel', 'say')
LISTS = ('kill_next', 'tgt_skill', 'after_cast', 'move_iv', 'click_dist', 'click_ang', 'move_cast_left', 'rank')

# where you look: the camera is not known to the bot (nor sent to the server). Its stand-in is the way of your last run
# click (within LOOK_MS), else the way to the mob before. The angle off it, in buckets (degrees):
ANG_EDGES = (30, 60, 90, 135, 181)
LOOK_MS = 5000
RANK_MAX = 7
# you run on toward the next mob during a cast only when it is far: the chance by its distance (buckets, units)
RUN_EDGES = (250, 400, 550, 700, 10 ** 9)
# a spot of its own: runs whose middle is farther than this from every spot so far (you play each spot your way)
SPOT_JOIN = 3000


def run_bucket(d):
    for k, e in enumerate(RUN_EDGES):
        if d < e:
            return k
    return len(RUN_EDGES) - 1


# ---------------------------------------------------------------------------------------------------------- reading
def load_runs(folder, char):
    """the runs of a character: the parts of one run (<char>_<date>_<time>_<n>.jsonl) together, in time order"""
    runs = defaultdict(list)
    files = sorted(glob.glob(os.path.join(folder, char + '_*.jsonl')))
    for f in files:
        run = re.sub(r'_\d+\.jsonl$', '', os.path.basename(f))
        for raw in open(f, encoding='ascii', errors='replace'):
            try:
                runs[run].append(json.loads(raw))
            except ValueError:
                pass
    out = []
    for run in sorted(runs):
        L = sorted(runs[run], key=lambda x: x['t'])
        out.append((run, L))
    return files, out


MATCH_MS = 400           # a bot call and its client packet: this close in time


def actions_of(L, info=None):
    """the actions of a run. Yours: as recorded. The bot's runs have its calls ("src": "bot") and the client's packets
    ("src": "hook"): each call is paired with its packet (the same kind, mob / skill, within MATCH_MS) - the packet as it
    went is the truth; a call with no packet (Engine.DMoveTo does not go through the client) counts as itself; a packet
    with no call is a hand action during the bot's run (you clicked) - left out. info: counts per kind"""
    evs = [x for x in L if x.get('ev') and x['ev'].get('k') in ACTS and 'me' in x]
    if not any(x['ev'].get('src') for x in evs):
        return evs
    calls = [x for x in evs if x['ev'].get('src') == 'bot']
    hooks = [x for x in evs if x['ev'].get('src') == 'hook']
    free = defaultdict(list)
    for h in hooks:
        free[h['ev']['k']].append(h)
    used = set()
    out = []
    for c in calls:
        k, got = c['ev']['k'], None
        for h in free[k]:
            if id(h) in used or abs(h['t'] - c['t']) > MATCH_MS:
                continue
            if k == 'action' and h['ev'].get('oid') != c['ev'].get('oid'):
                continue
            if k == 'skill' and h['ev'].get('id') != c['ev'].get('id'):
                continue
            got = h
            break
        if info is not None:
            info['calls'][k] += 1
        if got:
            used.add(id(got))
            out.append(got)
            if info is not None:
                info['seen'][k] += 1
        else:
            out.append(c)
    if info is not None:
        for h in hooks:
            if id(h) not in used:
                info['manual'][h['ev']['k']] += 1
    out.sort(key=lambda x: x['t'])
    return out


def pct(a, p):
    a = sorted(a)
    return a[int((len(a) - 1) * p / 100)] if a else 0


def angle(ax, ay, bx, by):
    """signed angle (degrees) from vector a to vector b"""
    d = math.degrees(math.atan2(by, bx) - math.atan2(ay, ax))
    while d > 180:
        d -= 360
    while d < -180:
        d += 360
    return d


def ang_bucket(a):
    a = abs(a)
    for k, e in enumerate(ANG_EDGES):
        if a < e:
            return k
    return len(ANG_EDGES) - 1


def npc_of(line, oid):
    for n in line['npc']:
        if n[0] == oid:
            return n
    return None


def run_center(L):
    xs = sorted(x['me']['x'] for x in L if x.get('ev') is None and 'me' in x)
    ys = sorted(x['me']['y'] for x in L if x.get('ev') is None and 'me' in x)
    return (xs[len(xs) // 2], ys[len(ys) // 2]) if xs else None


def spots_of(runs):
    """the runs (with actions) grouped by spot: [cx, cy, [runs]] - a run joins the spot whose first middle is within
    SPOT_JOIN of its own"""
    spots = []
    for r in runs:
        if not actions_of(r[1]):
            continue
        c = run_center(r[1])
        if not c:
            continue
        for s in spots:
            if math.hypot(s[0] - c[0], s[1] - c[1]) <= SPOT_JOIN:
                s[2].append(r)
                break
        else:
            spots.append([c[0], c[1], [r]])
    return spots


# ---------------------------------------------------------------------------------------------------------- counting
def compute(runs):
    """the lists and counts of a set of runs (you or the bot)"""
    st = {k: [] for k in LISTS + ('press_dist', 'look_ang', 'runon_frac', 'cantsee_next')}
    st.update(cs_n=0, cs_moved=0)
    st.update(skills=Counter(), casts=0, casts_moved=0, moves=0, dbl=0, actions=0, xs=[], ys=[],
              run_av=[0] * len(RUN_EDGES), run_pk=[0] * len(RUN_EDGES),
              ang_av=[0] * len(ANG_EDGES), ang_pk=[0] * len(ANG_EDGES),
              rank_av=[0] * (RANK_MAX + 1), rank_pk=[0] * (RANK_MAX + 1), runs=0,
              info={'calls': Counter(), 'seen': Counter(), 'manual': Counter()})
    for name, L in runs:
        evs = actions_of(L, st['info'])
        snaps = [x for x in L if x.get('ev') is None and 'me' in x]
        st['cantsee'] = st.get('cantsee', 0) + sum(1 for x in L if x.get('ev') and x['ev'].get('k') == 'sysmsg'
                                                   and x['ev'].get('id') == 181)
        # "Cannot see target.": what came next - the skill pressed again how soon, a run click before it or not
        for x in L:
            if not (x.get('ev') and x['ev'].get('k') == 'sysmsg' and x['ev'].get('id') == 181):
                continue
            moved = False
            for g in evs:
                if g['t'] <= x['t']:
                    continue
                if g['t'] - x['t'] > 8000 or g['ev']['k'] == 'action':
                    break
                if g['ev']['k'] == 'move':
                    moved = True
                if g['ev']['k'] == 'skill':
                    st['cs_n'] += 1
                    st['cs_moved'] += moved
                    st['cantsee_next'].append(g['t'] - x['t'])
                    break
        if not evs:
            continue                              # a run with no action (the hooks were off)
        st['runs'] += 1
        st['actions'] += len(evs)
        for s in snaps:
            st['xs'].append(s['me']['x'])
            st['ys'].append(s['me']['y'])
        # a mob we fought died -> the next mob clicked. The death lies between the last snapshot seeing it alive and the
        # first seeing it dead - or the next click, when that came sooner (a quick hand: the click before the snapshot);
        # its middle is the estimate. (Taking only the deaths seen while it was still our target dropped the quick
        # clicks: the profile came out slower than the hand)
        last_alive, ours, done = {}, {}, set()
        clicks = [e['t'] for e in evs if e['ev']['k'] == 'action' and e['ev'].get('what') == 1]
        for s in snaps:
            for n in s['npc']:
                if n[6] == 0:
                    last_alive[n[0]] = s['t']
                    ours[n[0]] = s['me']['tg'] == n[0]        # our target while it was last seen alive
                elif ours.get(n[0]) and n[0] not in done and n[0] in last_alive:
                    done.add(n[0])
                    t0, t1 = last_alive[n[0]], s['t']
                    nxt = [c for c in clicks if c > t0]
                    if nxt and nxt[0] - t0 < 10000:
                        death = (t0 + min(t1, nxt[0])) / 2.0
                        st['kill_next'].append(int(nxt[0] - death))
        last_click = None                         # (dx, dy, t) of the last run click
        prev_tgt = 0
        for i, e in enumerate(evs):
            ev, me = e['ev'], e['me']
            k = ev['k']
            if k == 'action' and ev.get('what') == 1:
                # which mob of the ones alive round you: the nearest = 0, the 2nd nearest = 1 ...
                cand = sorted((n for n in e['npc'] if n[6] == 0 and n[8] == 1), key=lambda n: n[9])
                ids = [n[0] for n in cand]
                if ev['oid'] in ids:
                    st['rank'].append(ids.index(ev['oid']))
                    # ... and how far off the look (the last run click, else the mob before)
                    look = None
                    if last_click and e['t'] - last_click[2] < LOOK_MS and (last_click[0] or last_click[1]):
                        look = last_click[:2]
                    else:
                        p = npc_of(e, prev_tgt) if prev_tgt else None
                        if p and (p[2] or p[3]):
                            look = (p[2], p[3])
                    ch = npc_of(e, ev['oid'])
                    if look and ch and (ch[2] or ch[3]):
                        st['look_ang'].append(int(abs(angle(look[0], look[1], ch[2], ch[3]))))
                    near = [n for n in cand if n[9] < 1500]
                    if len(near) >= 2:
                        for r, n in enumerate(near):
                            rk = min(r, RANK_MAX)
                            st['rank_av'][rk] += 1
                            if n[0] == ev['oid']:
                                st['rank_pk'][rk] += 1
                            if look and (n[2] or n[3]):
                                b = ang_bucket(angle(look[0], look[1], n[2], n[3]))
                                st['ang_av'][b] += 1
                                if n[0] == ev['oid']:
                                    st['ang_pk'][b] += 1
                prev_tgt = ev['oid']
                # the mob clicked -> the first skill press at it
                for g in evs[i + 1:]:
                    if g['ev']['k'] == 'skill':
                        if g['t'] - e['t'] < 5000:
                            st['tgt_skill'].append(g['t'] - e['t'])
                        break
                    if g['ev']['k'] == 'action':
                        break
            elif k == 'skill':
                st['skills'][ev['id']] += 1
                n = npc_of(e, me['tg'])
                if n:
                    st['press_dist'].append(n[9])
                # the cast before it ended (time left of the last snapshot casting) -> this press, the same mob only
                prev = [s for s in snaps if s['t'] < e['t'] and e['t'] - s['t'] < 3000 and s['me']['cast']]
                if prev and not me['cast'] and prev[-1]['me']['tg'] == me['tg']:
                    end = prev[-1]['t'] + prev[-1]['me']['castl']
                    clicked = any(g['ev']['k'] == 'action' and end - 300 < g['t'] < e['t'] for g in evs)
                    if 0 <= e['t'] - end < 3000 and not clicked:
                        st['after_cast'].append(e['t'] - end)
                # a run click while this cast goes on (running on while the spell flies)
                st['casts'] += 1
                for g in evs[i + 1:]:
                    if g['t'] - e['t'] > 4000 or g['ev']['k'] == 'skill':
                        break
                    if g['ev']['k'] == 'move' and g['me']['cast']:
                        st['casts_moved'] += 1
                        break
                # ... by the next mob's distance (the next one clicked): how often, and how far of the way the click goes
                nxt = None
                for g in evs[i + 1:]:
                    if g['t'] - e['t'] > 4000:
                        break
                    if g['ev']['k'] == 'action' and g['ev']['oid'] != me['tg']:
                        nxt = g
                        break
                n0 = npc_of(e, nxt['ev']['oid']) if nxt else None
                if n0:
                    b = run_bucket(n0[9])
                    st['run_av'][b] += 1
                    mv = [g for g in evs[i + 1:] if g['ev']['k'] == 'move' and g['t'] < nxt['t'] and g['me']['cast']]
                    if mv:
                        st['run_pk'][b] += 1
                        m = mv[0]
                        n1 = npc_of(m, nxt['ev']['oid'])
                        d = n1[9] if n1 else n0[9]
                        if d > 0:
                            st['runon_frac'].append(int(round(100 * math.hypot(m['ev']['x'] - m['me']['x'],
                                                                                 m['ev']['y'] - m['me']['y']) / d)))
            elif k == 'move':
                st['moves'] += 1
                dx, dy = ev['x'] - me['x'], ev['y'] - me['y']
                last_click = (dx, dy, e['t'])
                st['click_dist'].append(int(math.hypot(dx, dy)))
                if me['cast']:
                    st['move_cast_left'].append(me['castl'])
                # how far off the line to the mob the click goes for: the next one clicked (a click during a cast
                # runs on to it - 10 deg off by hand), else, not casting, our mob (a run in to it)
                goal = None
                for g in evs[i + 1:]:
                    if g['t'] - e['t'] > 4000:
                        break
                    if g['ev']['k'] == 'action' and g['ev']['oid'] != me['tg']:
                        goal = npc_of(e, g['ev']['oid'])
                        break
                if goal is None and me['tg'] and not me['cast']:
                    goal = npc_of(e, me['tg'])
                    if goal and goal[6] == 1:
                        goal = None
                if goal and (goal[2] or goal[3]) and (dx or dy):
                    st['click_ang'].append(int(round(angle(goal[2], goal[3], dx, dy))))
                # the next click: how soon; the same point again soon = a double click
                for g in evs[i + 1:]:
                    if g['ev']['k'] == 'move':
                        dt = g['t'] - e['t']
                        if dt < 5000:
                            st['move_iv'].append(dt)
                        if dt < 600 and math.hypot(g['ev']['x'] - ev['x'], g['ev']['y'] - ev['y']) < 60:
                            st['dbl'] += 1
                        break
    return st


def share(a, b):
    return round(100 * a / b) if b else 0


# ---------------------------------------------------------------------------------------------------------- the profile
def spot_of(st):
    """the middle and the radius (95 % of where you stood + 150) of the runs counted in st"""
    xs, ys = st['xs'], st['ys']
    cx, cy = int(sorted(xs)[len(xs) // 2]), int(sorted(ys)[len(ys) // 2])
    return cx, cy, int(pct([math.hypot(x - cx, y - cy) for x, y in zip(xs, ys)], 95)) + 150


def profile_lines(st, pre):
    """the settings and lists of st, each key with the prefix pre ('' = all your recordings, 's1.' = spot 1 ...)"""
    cx, cy, radius = spot_of(st)
    skill = st['skills'].most_common(1)[0][0] if st['skills'] else 0
    reach = pct(st['press_dist'], 90) or 600
    w = lambda pk, av: [int(round(1000 * (p + 0.5) / (a + 1))) for p, a in zip(pk, av)]
    out = [
        '# skills you pressed: ' + ', '.join('%d x%d' % (s, c) for s, c in st['skills'].most_common()),
        pre + 'skill=%d' % skill,
        pre + 'range=%d' % reach,
        pre + 'spot=%d %d %d' % (cx, cy, radius),
        pre + 'move_cast_pct=%d' % share(st['casts_moved'], st['casts']),
        pre + 'dbl_pct=%d' % share(st['dbl'], st['moves']),
        pre + 'cantsee_move_pct=%d' % (share(st['cs_moved'], st['cs_n']) if st['cs_n'] else 50),
        # the chance of a mob there to be the one you take (x1000; +0.5 / +1 so an empty bucket is not "never")
        pre + 'ang_w=' + ' '.join(str(v) for v in w(st['ang_pk'], st['ang_av'])),
        pre + 'rank_w=' + ' '.join(str(v) for v in w(st['rank_pk'], st['rank_av'])),
        pre + 'runon_p=' + ' '.join(str(int(round(100 * (p + 0.5) / (a + 1)))) for p, a in zip(st['run_pk'], st['run_av'])),
        pre + 'runon_frac=' + ' '.join(str(v) for v in st['runon_frac']),
        pre + 'cantsee_next=' + ' '.join(str(v) for v in st['cantsee_next']),
    ]
    for k in LISTS:
        out.append(pre + '%s=%s' % (k, ' '.join(str(v) for v in st[k])))
    return out


def print_stats(title, st):
    cx, cy, radius = spot_of(st)
    print(title)
    for k in LISTS[:-1] + ('cantsee_next',):
        a = st[k]
        print('  %-15s n=%-4d median %-6d p10 %-6d p90 %d' % (k, len(a), pct(a, 50), pct(a, 10), pct(a, 90)) if a
              else '  %-15s none' % k)
    print('  angle off the look: taken / there %s' % ['%d/%d' % x for x in zip(st['ang_pk'], st['ang_av'])])
    print('  run on by the next mob\'s distance: ran / casts %s, the click %s %% of the way (median)'
          % (['%d/%d' % x for x in zip(st['run_pk'], st['run_av'])], pct(st['runon_frac'], 50)))
    print('  range %d, spot %d %d r %d, run on during a cast %d %%, double clicks %d %%, cannot see: run first %d of %d'
          % (pct(st['press_dist'], 90), cx, cy, radius, share(st['casts_moved'], st['casts']), share(st['dbl'], st['moves']),
             st['cs_moved'], st['cs_n']))


def learn(char):
    """profile_<char>.txt: a section per spot (keys "s1." ...: you play each spot your way - the bot takes the one
    nearest to where it starts) and one of all your recordings (no prefix: a spot not recorded)"""
    files, runs = load_runs(DATA, char)
    st = compute(runs)
    if not st['actions']:
        print(char + ': no action of yours in the recordings (the hooks were off?) - nothing learnt')
        return None
    spots = spots_of(runs)
    prof = ['# NeuroFarm profile of %s - neuro_learn.py %s from %d file(s), %d actions of yours, %d spot(s)'
            % (char, time.strftime('%Y-%m-%d %H:%M'), len(files), st['actions'], len(spots)),
            '# lists: neuro_farm.txt draws each pause / click from them (+-8 %); single numbers: settings',
            '# "sN.key": spot N only (the bot takes the spot nearest to where it starts); no prefix: all recordings']
    line = []
    sts = []
    for k, (sx, sy, sruns) in enumerate(spots, 1):
        s = compute(sruns)
        sts.append(s)
        cx, cy, r = spot_of(s)
        line += [k, cx, cy, r]
    prof.append('spots=' + ' '.join(str(v) for v in line))
    prof.append('# ---------- all your recordings ----------')
    prof += profile_lines(st, '')
    for k, s in enumerate(sts, 1):
        prof.append('# ---------- spot %d: %d run(s), %d actions ----------' % (k, len(spots[k - 1][2]), s['actions']))
        prof += profile_lines(s, 's%d.' % k)
    path = os.path.join(HERE, 'profile_%s.txt' % char)
    open(path, 'wb').write(('\r\n'.join(prof) + '\r\n').encode('ascii'))
    print('%s: %d actions, %d spot(s) -> %s' % (char, st['actions'], len(spots), path))
    for k, s in enumerate(sts, 1):
        print_stats('spot %d (%d run(s)):' % (k, len(spots[k - 1][2])), s)
    return path


# ---------------------------------------------------------------------------------------------------------- the check
def check(char, all_runs=False):
    """you (data\\) next to the bot (data_bot\\): the same measures. The bot's last run only (each run may be of
    another version / profile), all of them with all_runs"""
    hf, hand = load_runs(DATA, char)
    bf, bot = load_runs(DATA_BOT, char)
    if not bf:
        print('No bot recording of %s in %s: run neuro_farm.txt first' % (char, DATA_BOT))
        return
    if not all_runs:
        bot = bot[-1:]
    # you on the same spot as the bot (its last run's middle), else all of you
    bc = run_center(bot[-1][1])
    same = None
    for sx, sy, sruns in spots_of(hand):
        if bc and math.hypot(sx - bc[0], sy - bc[1]) <= SPOT_JOIN:
            same = sruns
            break
    if same:
        hand = same
        hf = [r[0] for r in same]
    else:
        print('(no recording of yours on the bot\'s spot - you on all your spots)')
    h, b = compute(hand), compute(bot)
    span = sum((L[-1]['t'] - L[0]['t']) for _, L in bot) // 1000 if bot else 0
    print('%s: you %d file(s) %d actions | the bot: %s (%d s) %d actions' % (
        char, len(hf), h['actions'], 'all %d runs' % len(bot) if all_runs else 'the last run ' + bot[0][0], span, b['actions']))
    inf = b['info']
    for k in sorted(inf['calls']):
        c, s = inf['calls'][k], inf['seen'][k]
        print('  the bot\'s %-7s %4d calls, %4d seen going out through the client%s' % (
            k, c, s, '' if s * 2 >= c else '  <- not through the client: counted by its calls'))
    if inf['manual']:
        print('  left out - your own hand actions during the bot\'s run: ' +
              ', '.join('%s %d' % kv for kv in sorted(inf['manual'].items())))
    row = lambda name, a, c: print('  %-34s %-26s %s' % (name, a, c))
    row('', 'you: median (p10 - p90)', 'the bot: median (p10 - p90)')
    names = {'kill_next': 'mob died -> next action, ms', 'tgt_skill': 'mob clicked -> skill, ms',
             'after_cast': 'cast over -> pressed again, ms', 'move_iv': 'run click -> next click, ms',
             'click_dist': 'click distance', 'click_ang': 'click off the line to the mob, deg',
             'move_cast_left': 'cast left at a run click, ms', 'look_ang': 'mob taken: angle off the look, deg'}
    fmt = lambda a: '%d (%d - %d) n=%d' % (pct(a, 50), pct(a, 10), pct(a, 90), len(a)) if a else '-'
    for k, n in names.items():
        if k == 'click_ang':                      # how far off: either side alike
            row(n, fmt([abs(v) for v in h[k]]), fmt([abs(v) for v in b[k]]))
        else:
            row(n, fmt(h[k]), fmt(b[k]))
    sh = lambda s, k: share(sum(1 for v in s['look_ang'] if v < k), len(s['look_ang']))
    row('mob taken within 90 deg of the look, %', sh(h, 90), sh(b, 90))
    row('the nearest mob taken, %', share(h['rank'].count(0), len(h['rank'])), share(b['rank'].count(0), len(b['rank'])))
    row('run on during a cast, % of casts', share(h['casts_moved'], h['casts']), share(b['casts_moved'], b['casts']))
    rb = lambda s: ' '.join('%d/%d' % x for x in zip(s['run_pk'], s['run_av']))
    row('  ... by the next mob <%s / farther' % '/<'.join(str(e) for e in RUN_EDGES[:-1]), rb(h), rb(b))
    row('  ... the click, % of the way to it', fmt(h['runon_frac']), fmt(b['runon_frac']))
    sk = lambda s: '%.2f' % (sum(s['skills'].values()) / max(1, len(s['tgt_skill'])))
    row('skill presses per mob', sk(h), sk(b))
    cs = lambda s: '%d (%.1f per 100 mobs)' % (s.get('cantsee', 0), 100.0 * s.get('cantsee', 0) / max(1, len(s['tgt_skill'])))
    row('"Cannot see target."', cs(h), cs(b))
    row('double clicks, % of clicks', share(h['dbl'], h['moves']), share(b['dbl'], b['moves']))


if __name__ == '__main__':
    args = sys.argv[1:]
    if args and args[0] == '--check':
        every = '--all' in args
        names = [a for a in args[1:] if a != '--all']
        for c in names or sorted({re.sub(r'_\d{6}_\d{6}_\d+\.jsonl$', '', os.path.basename(f))
                                  for f in glob.glob(os.path.join(DATA_BOT, '*.jsonl'))}):
            check(c, every)
    else:
        chars = args or sorted({re.sub(r'_\d{6}_\d{6}_\d+\.jsonl$', '', os.path.basename(f))
                                for f in glob.glob(os.path.join(DATA, '*.jsonl'))})
        if not chars:
            print('No recordings in ' + DATA)
        for c in chars:
            learn(c)
