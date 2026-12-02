# AI Board

The user commands, status meanings, hierarchy and Quick Look format are in [README.md](README.md).
The SQLite schema and item writes live in `aiboard/store.py`. Views, cell layout and export publication live in `aiboard/views.py`, `layout.py` and `exports.py`. The CLI is `aiboard/cli.py`.

Run `make check`. The suite uses temporary databases and ten real CLI processes. Run `make install-local` to replace the Toolbelt executable after verification. Use a disposable `--db` for demonstrations and tests. The board and exported work records are local user data.
