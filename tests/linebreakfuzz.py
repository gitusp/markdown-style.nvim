#!/usr/bin/env python3
"""Lay out random headings in random 'linebreak' windows and audit each flush.

    python3 tests/linebreakfuzz.py [--seeds N] [--first SEED]

Standard library only. docs/design.md (自動のテスト) describes the checks. A seed that fails prints
its options and its file, so that `--first SEED --seeds 1` plays it again.
"""

import argparse
import random
import sys

import run

HEIGHT = 120
QUIET = 0.03
LETTERS = "abcdefghijklmnopqrstuvwxyz"
WIDE = "見出し日本語漢字表"
BREAKAT = "-/."


def letters(rng, most):
    return "".join(rng.choice(LETTERS) for _ in range(rng.randint(1, most)))


def word(rng):
    kind = rng.random()
    if kind < 0.1:
        return "".join(rng.choice(WIDE) for _ in range(rng.randint(1, 5)))
    w = letters(rng, 14)
    if kind < 0.2:
        return f"**{w}**"
    if kind < 0.27:
        return f"`{w}`"
    if kind < 0.32:
        return f"[{w}](https://example.com/{w})"
    if kind < 0.42:
        return w + rng.choice(BREAKAT) + letters(rng, 8)
    return w


def case(rng):
    width = rng.randint(16, 64)
    lines = ["top"]
    for _ in range(6):
        prefix = rng.choice(["", "", "", "- ", "  "])
        level = rng.choice([1, 1, 2, 3])
        lines.append(prefix + "#" * level + " " + " ".join(word(rng) for _ in range(rng.randint(2, 10))))
        lines.append("body")
    options = ["linebreak", "showbreak=" + rng.choice(["", "", ">", ">>>", ">>>>>>>>>>"])]
    if rng.random() < 0.4:
        options.append("breakindent")
    if rng.random() < 0.3:
        options.append("number")
    if rng.random() < 0.2:
        options.append("cpoptions+=n")
    options.append("conceallevel=" + rng.choice("22213"))
    return width, " ".join(options), "\n".join(lines) + "\n"


def fuzz(seed):
    width, options, text = case(random.Random(seed))
    errors = []
    screen = run.Screen()
    with run.Nvim() as nv:
        consumed = 0

        def replay():
            nonlocal consumed
            for msg in nv.msgs[consumed:]:
                if msg[0] == 2 and msg[1] == "redraw":
                    for name, *calls in msg[2]:
                        for args in calls:
                            screen.apply(name, args)
                            if name == "flush":
                                errors.extend(f"audit {e}" for e in screen.audit())
            consumed = len(nv.msgs)

        md = nv.dir / "test.md"
        md.write_text(text)
        try:
            nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
            nv.call("nvim_ui_attach", width, HEIGHT, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            nv.call("nvim_command", f"edit {md}")
            nv.call("nvim_command", f"set {options}")
            replay()
        except run.Timeout as e:
            replay()
            errors.append(f"{e}. The grid ends with:")
            errors.extend(screen.tail())
        except run.Fail as e:
            errors.append(str(e))
    return errors, f"{width} columns, set {options}", text


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--seeds", type=int, default=20)
    parser.add_argument("--first", type=int, default=0)
    args = parser.parse_args()
    run.QUIET = QUIET
    failed = 0
    for seed in range(args.first, args.first + args.seeds):
        errors, window, text = fuzz(seed)
        if errors:
            failed += 1
            print(f"FAIL seed {seed}: {window}")
            for e in errors[:20]:
                print(f"  {e}")
            print("".join(f"  |{line}\n" for line in text.splitlines()), end="")
        else:
            print(f"ok   seed {seed}")
    print(f"{args.seeds - failed} of {args.seeds} seeds passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
