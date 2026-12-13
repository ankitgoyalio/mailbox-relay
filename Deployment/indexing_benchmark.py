"""Report manually observed timings. See docs/indexing-benchmark.md."""

import json
import sys


def seconds(ms):
    return f"{ms // 1000}.{ms % 1000:03d}s"


def compare(name, ms, target, met):
    print(f"{name} {seconds(ms)} ({target}) {'PASS' if met else 'MISS'}")


def count(value, minimum=0):
    if type(value) is not int or value < minimum:
        raise ValueError
    return value


def report(sample):
    if sample["source"] not in ("fixture", "live") or sample["tier"] not in ("standard", "paid", "unknown"):
        raise ValueError
    mailboxes = [sample["primary"], sample["secondary"]]
    cached = count(sample["validationMs"], 1)
    for box in mailboxes:
        if count(box["resumedMessages"]) > count(box["indexed"], 1):
            raise ValueError
        count(box["cachedMessages"], 1)
        count(box["scanEndMs"], 1)
        if count(box["finalRefreshMs"]) > cached:
            raise ValueError
    interactive = count(sample["setupMs"], 1) - count(sample["consentMs"])
    cold = max(box["scanEndMs"] for box in mailboxes)
    pauses = sample["interruptionsMs"]
    if interactive <= 0 or not isinstance(pauses, list) or sum(count(p) for p in pauses) > cold:
        raise ValueError

    if sample["source"] == "fixture":
        print("Fixture only. Live targets and free tier unverified.")
    else:
        tier = {"standard": "PASS (Standard)", "unknown": "unverified", "paid": "MISS (paid)"}
        print(f"Operator-reported live run. Free tier {tier[sample['tier']]}.")
    compare("Interactive setup", interactive, "<60s", interactive < 60000)
    compare("Cold indexing", cold, "<=4200s", cold <= 4200000)
    print(f"Interruptions {len(pauses)} totaling {seconds(sum(pauses))} (included in cold indexing)")
    compare("Cached validation", cached, "<10s", cached < 10000)
    for role, box in zip(("Primary", "Secondary"), mailboxes):
        print(f"{role} {box['indexed']} indexed, {box['resumedMessages']} resumed, "
              f"{box['cachedMessages']} cached, final refresh {seconds(box['finalRefreshMs'])}")


if __name__ == "__main__":
    try:
        report(json.load(sys.stdin))
    except (ValueError, KeyError, TypeError):
        sys.exit("Invalid benchmark observations. See docs/indexing-benchmark.md.")
