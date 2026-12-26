"""Accept a release version only when it is higher than every earlier one. Earlier tags come on standard input.

    python3 scripts/check-version.py 1.2.3 < tags
"""
import re
import sys

NUMBER = r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"


def parse(text):
    match = re.fullmatch(NUMBER, text)
    return tuple(map(int, match.groups())) if match else None


def check(version, tags):
    wanted = parse(version)
    if wanted is None:
        return "The version must look like 1.2.3."
    earlier = [found for tag in tags if (found := parse(tag.strip().removeprefix("v")))]
    if earlier and wanted <= max(earlier):
        return f"{version} is not higher than {'.'.join(map(str, max(earlier)))}."
    return None


if __name__ == "__main__":
    problem = check(sys.argv[1], sys.stdin.read().splitlines())
    if problem:
        sys.exit(problem)
