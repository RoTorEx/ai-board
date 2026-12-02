import unittest

from aiboard.layout import cluster_width, clusters, table, width, wrap


class LayoutTests(unittest.TestCase):
    def test_reference_cell_widths(self):
        for text, expected in {
            "A": 1, "Ж": 1, "Яблоко": 6, "e\u0301": 1, "q\u0307": 1, "\u0301": 0,
            "界": 2, "Ａ": 2, "✓": 1, "→": 1, "█░": 2, "🔴": 2, "⚪": 2,
            "⌚": 2, "♥": 1, "♥︎": 1, "♥️": 2, "✈︎": 1, "✈️": 2, "1️⃣": 2, "⬅️": 2, "‼️": 2,
            "👍🏽": 2, "🇵🇱": 2, "🇵🇱🇯🇵": 4, "👩🏽‍💻": 2, "👨‍👩‍👧‍👦": 2,
            "🏳️‍🌈": 2, "가": 2, "\u1100\u1161": 2, "今🙂q\u0307": 5,
        }.items():
            with self.subTest(text=text):
                self.assertEqual(width(text), expected)

    def test_wrapping_never_splits_emoji_and_positions_every_divider(self):
        line = "👩🏽‍💻👩🏽‍💻🇵🇱1️⃣界q\u0307"
        self.assertEqual(wrap(line, 4), ["👩🏽‍💻👩🏽‍💻", "🇵🇱1️⃣", "界q\u0307"])
        rendered = table(["A", "B", "C"], [4, 8, 7],
                         [[line, "✓ Тест\n→ ещё ✈️", "ASCII 界 👨‍👩‍👧‍👦"], ["x", "終", ""]])
        for row in rendered.splitlines():
            self.assertEqual(width(row), 29, row)
            if row.startswith("│"):
                positions = []
                column = 0
                for cluster in clusters(row):
                    if cluster == "│":
                        positions.append(column)
                    column += 8 - column % 8 if cluster == "\t" else cluster_width(cluster)
                self.assertEqual(positions, [0, 7, 18, 28], row)
