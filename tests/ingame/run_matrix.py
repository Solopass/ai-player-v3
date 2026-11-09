r"""Run the build book on several seeds, one after the other, and print one row per seed.

    .venv/Scripts/python tests/ingame/run_matrix.py [--minutes 45] [--speed 4] [--label m] [--seeds 1 2 3]

Each row comes from that seed's soak report in tests/ingame/soak-out/. The bar is red science
producing by minute 40. Exit code 0 when at least 4 of 5 seeds (or all, for fewer) make the bar.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parents[1]))

from run_soak import DEFAULT_OUT, SEEDS  # noqa: E402

RED_BY_MINUTE = 40


def row(label: str, seed: int) -> dict:
    data = json.loads((DEFAULT_OUT / f"soak-report-{label}.json").read_text(encoding="utf8"))
    final = data["evaluation"]["final"]
    red_at = data["milestones"].get("red-producing")
    return {
        "seed": seed, "red_at": red_at, "red_per_min": final.get("red_per_min"),
        "techs": (data["samples"][-1].get("techs") if data["samples"] else None),
        "step": final.get("bb_step"), "faults": "; ".join(final.get("bb_faults") or []) or "-",
        "made_bar": red_at is not None and red_at <= RED_BY_MINUTE,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--minutes", type=int, default=45)
    ap.add_argument("--speed", type=float, default=4)
    ap.add_argument("--label", default="matrix")
    ap.add_argument("--seeds", type=int, nargs="*", default=SEEDS)
    args = ap.parse_args()

    rows = []
    for seed in args.seeds:
        label = f"{args.label}-{seed}"
        code = subprocess.call([sys.executable, str(HERE / "run_soak.py"), "--no-llm", "--seed", str(seed),
                                "--minutes", str(args.minutes), "--speed", str(args.speed), "--label", label,
                                "--buildbook", "--stall-min", "0"])
        try:
            rows.append(row(label, seed))
        except (OSError, KeyError, ValueError) as e:
            rows.append({"seed": seed, "red_at": None, "red_per_min": None, "techs": None, "step": None,
                         "faults": f"no report (exit {code}): {e}", "made_bar": False})

    print("\n| seed | red at min | red/min | techs | step | blocker |\n|---|---|---|---|---|---|")
    for r in rows:
        print(f"| {r['seed']} | {r['red_at']} | {r['red_per_min']} | {r['techs']} | {r['step']} | {r['faults']} |")
    made = sum(r["made_bar"] for r in rows)
    need = 4 if len(rows) == 5 else len(rows)
    print(f"\n{made}/{len(rows)} seeds made working red science by minute {RED_BY_MINUTE} (need {need})")
    return 0 if made >= need else 1


if __name__ == "__main__":
    raise SystemExit(main())
