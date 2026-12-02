"""Wrap by terminal cells. Emoji and their modifiers stay together across line breaks."""

import unicodedata as ud
from functools import lru_cache

from .emoji import emoji_base

def regional(char):
    return 0x1F1E6 <= ord(char) <= 0x1F1FF


def extension(char):
    n = ord(char)
    return (ud.category(char) in ("Mn", "Me", "Mc") or 0x1F3FB <= n <= 0x1F3FF
            or 0xE0020 <= n <= 0xE007F)


def clusters(value):
    # NFC also joins decomposed Hangul syllables. Text and measurement use the same clusters.
    text = ud.normalize("NFC", value)
    at = 0
    while at < len(text):
        start = at
        base = text[at]
        at += 1
        if regional(base) and at < len(text) and regional(text[at]):
            at += 1
        while at < len(text):
            if extension(text[at]):
                at += 1
            elif text[at] == "\u200d" and at + 1 < len(text) and emoji_base(base) and emoji_base(text[at + 1]):
                at += 2
            else:
                break
        yield text[start:at]


@lru_cache(maxsize=2048)
def cluster_width(cluster):
    base = cluster[0]
    if ud.category(base) in ("Cf", "Cc", "Mn", "Me"):
        return 0
    if (regional(base) and len(cluster) > 1 or "\u20e3" in cluster or
            "\ufe0f" in cluster and emoji_base(base) or "\u200d" in cluster and emoji_base(base)):
        return 2
    return 2 if ud.east_asian_width(base) in ("W", "F") else 1


def width(text, start=0):
    column = start
    for cluster in clusters(text):
        column += (8 - column % 8) if cluster == "\t" else cluster_width(cluster)
    return column - start


def fallback_text(text):
    return any(cluster_width(c) != 1 or len(c) > 1 for c in clusters(text))


def expand_tabs(line):
    cells = []
    column = 0
    for cluster in clusters(line):
        if cluster == "\t":
            cluster = " " * (8 - column % 8)
            column += len(cluster)
        else:
            column += cluster_width(cluster)
        cells.append(cluster)
    return "".join(cells)


def wrap(text, limit):
    lines = []
    for paragraph in str(text).split("\n"):
        line = ""
        used = 0
        for word in paragraph.split():
            size = width(word)
            if line and used + 1 + size > limit:
                lines.append(line)
                line, used = "", 0
            if line:
                line += " "
                used += 1
            for cluster in clusters(word):
                cells = cluster_width(cluster)
                if line and used + cells > limit:
                    lines.append(line)
                    line, used = "", 0
                line += cluster
                used += cells
        lines.append(line)
    return lines


def table(headings, sizes, rows):
    def divider(left, join, right):
        return left + join.join("─" * (size + 2) for size in sizes) + right

    def append_row(cells):
        columns = []
        start = 0
        for value, size in zip(cells, sizes):
            end = start + size + 3
            stop = end - end % 8
            # Quick Look draws fallback glyphs with fractional advances. Leave
            # room for a real tab to snap the next border back to the cell grid.
            room = stop - start - 2
            limit = min(size, room - 4) if room >= 8 and fallback_text(value) else size
            columns.append((wrap(value, limit), start, end))
            start = end
        for index in range(max(len(column) for column, _, _ in columns)):
            fields = ["│"]
            for column, start, end in columns:
                value = column[index] if index < len(column) else ""
                position = start + 2 + width(value)
                stop = end - end % 8
                if fallback_text(value) and stop - position >= 2:
                    cjk = sum(cluster_width(c) == 2 and not emoji_base(c[0]) for c in clusters(value))
                    margin = 2 if cjk >= 6 else 4
                    padding = " " * max(0, stop - margin - position) + "\t" + " " * (end - stop)
                else:
                    padding = " " * (end - position)
                fields.extend((" ", value, padding, "│"))
            lines.append("".join(fields))

    lines = [divider("┌", "┬", "┐")]
    append_row(headings)
    for row in rows:
        lines.append(divider("├", "┼", "┤"))
        append_row(row)
    lines.append(divider("└", "┴", "┘"))
    return "\n".join(lines)
