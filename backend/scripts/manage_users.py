"""Create, change, list and remove accounts.

    python scripts/manage_users.py add "Dr Name" --role reviewer
    python scripts/manage_users.py list
    python scripts/manage_users.py remove "Dr Name"

`add` asks for the password. Using it for an existing name changes the role and
the password, and ends that account's sessions.
"""

import argparse
import getpass
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.core import auth  # noqa: E402


def main() -> None:
    parser = argparse.ArgumentParser(description="Manage accounts.")
    commands = parser.add_subparsers(dest="command", required=True)
    add = commands.add_parser("add", help="create or change an account")
    add.add_argument("name")
    add.add_argument("--role", choices=list(auth.PERMISSIONS), required=True)
    commands.add_parser("list")
    commands.add_parser("remove").add_argument("name")
    args = parser.parse_args()

    if args.command == "add":
        password = getpass.getpass(
            f"Password for {args.name} (at least {auth.MIN_PASSWORD_LENGTH} characters): ")
        if password != getpass.getpass("Repeat the password: "):
            raise SystemExit("The passwords differ. Nothing was changed.")
        try:
            auth.save_user(args.name, args.role, password)
        except ValueError as exc:
            raise SystemExit(str(exc)) from exc
        print(f"Saved {args.name} ({args.role}).")
    elif args.command == "remove":
        print("Removed." if auth.remove_user(args.name) else "No such account.")
    else:
        for user in auth.list_users():
            print(f"{user.role:9} {user.name}")


if __name__ == "__main__":
    main()
