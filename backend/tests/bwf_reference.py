"""An independent BWF referee for the scoring conformance tests.

Written from the Laws of Badminton (Laws 7, 8, 10, 11) and the recording semantics stated in
rally.score_match's docstring, and deliberately structured differently from rally._Score: it
replays the whole rally history every time it is asked about a state (no incremental mutable
state is shared with the app), keeps players in a fixed table, and derives ends, courts and
servers from the score history instead of tracking them as flags.

Recording semantics (beyond the Laws, from the score_match contract):
  * pairs are named by the end they start game 1 at: A = near, B = far, for the whole recording;
  * a rally with an unknown winner leaves the score unchanged;
  * the rally after match over starts a new match at 0-0, served by the last match's winner
    from the right court; nobody changes ends after the final game (Law 8.1), so A / B keep
    their ends and names;
  * doubles: starters[pair][g-1] is the pair's player in the right court at the start of game g
    (the last entry repeats; default A1 / B1).
"""
from __future__ import annotations

from dataclasses import dataclass, field

PAIRS = {"A": ("A1", "A2"), "B": ("B1", "B2")}
OTHER = {"A": "B", "B": "A", "near": "far", "far": "near"}


@dataclass
class Format:
    games_to_win: int = 2
    points: int = 21
    cap: int = 30
    interval: int = 11
    doubles: bool = False
    starters: dict = field(default_factory=dict)
    first_server: str = "near"

    def starter(self, pair: str, game: int) -> str:
        lst = self.starters.get(pair)
        lst = [lst] if isinstance(lst, str) else list(lst or [])
        lst = lst or [PAIRS[pair][0]]
        return lst[min(game - 1, len(lst) - 1)]

    def game_won(self, mine: int, theirs: int) -> bool:
        """Law 7.3-7.5: first to `points` with a two-point lead, the side reaching `cap` wins."""
        return mine >= self.cap or (mine >= self.points and mine - theirs >= 2)


@dataclass
class Snapshot:
    """Everything the Laws say about the moment before a rally."""
    game: int
    games: dict
    points: dict
    server: str                  # pair
    a_at: str                    # end where pair A stands
    courts: dict                 # doubles: player -> 'right' | 'left'
    match_over: bool             # the previous rally ended the match
    interval_done: bool


class Referee:
    def __init__(self, fmt: Format):
        self.f = fmt

    # ── replay ──────────────────────────────────────────────────────────────
    def _fresh_game(self, game: int, games: dict, server: str, a_at: str) -> Snapshot:
        courts = {}
        if self.f.doubles:
            for pair, players in PAIRS.items():
                s = self.f.starter(pair, game)
                courts[s] = "right"
                courts[players[1] if s == players[0] else players[0]] = "left"
        return Snapshot(game, dict(games), {"A": 0, "B": 0}, server, a_at, courts, False, False)

    def start(self) -> Snapshot:
        first = "A" if self.f.first_server != "far" else "B"
        return self._fresh_game(1, {"A": 0, "B": 0}, first, "near")

    def pair_at(self, s: Snapshot, end: str) -> str:
        return "A" if s.a_at == end else "B"

    def end_of(self, s: Snapshot, pair: str) -> str:
        return s.a_at if pair == "A" else OTHER[s.a_at]

    def court(self, s: Snapshot) -> str:
        """Law 10.1.1 / 11.1.1: the server's even score -> right court, odd -> left."""
        return "right" if s.points[s.server] % 2 == 0 else "left"

    def in_court(self, s: Snapshot, pair: str, court: str) -> str:
        return next(p for p in PAIRS[pair] if s.courts[p] == court)

    def opened(self, s: Snapshot) -> tuple[Snapshot, bool]:
        """A rally after match over opens the next match (0-0, winner serves, ends kept)."""
        if not s.match_over:
            return s, False
        return self._fresh_game(1, {"A": 0, "B": 0}, s.server, s.a_at), True

    def play(self, s: Snapshot, end: str) -> tuple[Snapshot, dict]:
        """The pair at `end` wins the rally; returns the state after it and the rally's events."""
        s, _ = self.opened(s)
        winner = self.pair_at(s, end)
        loser = OTHER[winner]
        points = dict(s.points)
        points[winner] += 1
        courts = dict(s.courts)
        if self.f.doubles and winner == s.server:          # Law 11.3.1: serving pair swaps courts
            for p in PAIRS[winner]:
                courts[p] = "right" if courts[p] == "left" else "left"
        # Law 10.3 / 11.3: the rally winner serves next (side-out: nobody moves).
        server = winner
        as_played = {e: points[self.pair_at(s, e)] for e in ("near", "far")}
        ev = {"score": as_played, "score_by_player": dict(points), "game_over": False,
              "game_winner": None, "match_over": False, "ends_changed": False}
        games = dict(s.games)
        if self.f.game_won(points[winner], points[loser]):
            games[winner] += 1
            ev.update(game_over=True, game_winner=end)
            ev["games"] = {e: games[self.pair_at(s, e)] for e in ("near", "far")}
            ev["games_by_player"] = dict(games)
            if games[winner] >= self.f.games_to_win:
                ev["match_over"] = True
                after = Snapshot(s.game, games, points, server, s.a_at, courts, True, s.interval_done)
            else:                                           # Law 7.6 / 8.1.1: winner serves, ends change
                ev["ends_changed"] = True
                after = self._fresh_game(s.game + 1, games, winner, OTHER[s.a_at])
            return after, ev
        ev["games"] = {e: games[self.pair_at(s, e)] for e in ("near", "far")}
        ev["games_by_player"] = dict(games)
        a_at, interval_done = s.a_at, s.interval_done
        deciding = s.game == 2 * self.f.games_to_win - 1
        if (deciding and self.f.interval > 0 and not interval_done
                and max(points.values()) == self.f.interval and min(points.values()) < self.f.interval):
            a_at, interval_done = OTHER[a_at], True       # Law 8.1.3: first to the interval mark
            ev["ends_changed"] = True
        return Snapshot(s.game, games, points, server, a_at, courts, False, interval_done), ev

    # ── what score_match reports ────────────────────────────────────────────
    def rows(self, winners: list[str]) -> list[dict]:
        s = self.start()
        out = []
        for i, w in enumerate(winners):
            s, new_match = self.opened(s)
            reasons = ["new_match"] if new_match else []
            row = {"rally": i, "game": s.game, "server": self.end_of(s, s.server),
                   "observed_server": "unknown", "service_court": self.court(s)}
            if self.f.doubles:
                c = self.court(s)
                row["server_player"] = self.in_court(s, s.server, c)
                row["receiver_player"] = self.in_court(s, OTHER[s.server], c)   # Law 11.1.4: diagonal
                row["positions"] = dict(sorted(s.courts.items()))
            if w in ("near", "far"):
                s, ev = self.play(s, w)
                row["winner"] = w
            else:
                reasons.append("winner_unknown")
                row["winner"] = "unknown"
                ev = {"score": {e: s.points[self.pair_at(s, e)] for e in ("near", "far")},
                      "games": {e: s.games[self.pair_at(s, e)] for e in ("near", "far")},
                      "score_by_player": dict(s.points), "games_by_player": dict(s.games),
                      "game_over": False, "game_winner": None, "match_over": False, "ends_changed": False}
            row.update(ev)
            row["next_server"] = self.end_of(s, s.server)
            row["uncertain"] = any(r != "new_match" for r in reasons)
            row["reasons"] = reasons
            out.append(row)
        return out

    def state_after(self, history: list[str]) -> Snapshot:
        s = self.start()
        for w in history:
            if w in ("near", "far"):
                s, _ = self.play(s, w)
            else:
                s, _ = self.opened(s)
        return s

    def implied_winner(self, history: list[str], seen: dict) -> str:
        """Who won the current rally, judged from what is seen as the next one starts."""
        seen = {k: v for k, v in seen.items() if v is not None}
        if not seen:
            return "unknown"
        fits = []
        for end in ("near", "far"):
            s, _ = self.play(self.state_after(history), end)
            s, _ = self.opened(s)
            c = self.court(s)
            view = {"server": self.end_of(s, s.server), "service_court": c,
                    "server_player": self.in_court(s, s.server, c) if self.f.doubles else None,
                    "receiver_player": self.in_court(s, OTHER[s.server], c) if self.f.doubles else None}
            if all(view[k] == v for k, v in seen.items()):
                fits.append(end)
        return fits[0] if len(fits) == 1 else "unknown"
