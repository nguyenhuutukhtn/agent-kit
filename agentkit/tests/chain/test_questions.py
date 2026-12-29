"""Unit tests for open-question wait decisions."""

from __future__ import annotations

import unittest

from agentkit.chain import questions


class QuestionsTest(unittest.TestCase):
    """Open-question wait cap and answer availability decisions."""

    def test_question_wait_cap_parsing(self):
        self.assertEqual(questions.question_wait_cap(None), 1800)
        self.assertEqual(questions.question_wait_cap(""), 1800)
        self.assertEqual(questions.question_wait_cap("bad"), 1800)
        self.assertEqual(questions.question_wait_cap("0"), 0)
        self.assertEqual(questions.question_wait_cap(" 45 "), 45)

    def test_open_question_expired_and_answer_ready(self):
        self.assertFalse(questions.open_question_expired(1000.0, 2799.0, 1800))
        self.assertTrue(questions.open_question_expired(1000.0, 2800.0, 1800))
        state = {"unanswered": True, "inbox_lines": 1, "answer_mtime": 0}
        self.assertFalse(questions.answer_ready(state, 1, 50))
        self.assertTrue(questions.answer_ready({"unanswered": False}, 1, 50))
        self.assertTrue(questions.answer_ready({"unanswered": True, "inbox_lines": 2}, 1, 50))
        self.assertTrue(questions.answer_ready({"unanswered": True, "inbox_lines": 1, "answer_mtime": 60}, 1, 50))
        self.assertFalse(questions.answer_ready({"unanswered": True, "inbox_lines": 1, "answer_mtime": 40}, 1, 50))


if __name__ == "__main__":
    unittest.main()
