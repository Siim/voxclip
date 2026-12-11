#!/usr/bin/env python3
"""Schema checks for agentThread.evictedSpend (ADR-R58) against the shared evicted-spend vectors.

evictedSpend is a plain decimal string that only schema v10 admits, under the same gate as queued chat turns."""
import copy
import json
import pathlib
import sys
import unittest

sys.dont_write_bytecode = True

from jsonschema import Draft202012Validator, FormatChecker
from validate import load_registry

ROOT = pathlib.Path(__file__).resolve().parents[2]
CASES = json.loads((ROOT / "shared/fixtures/agent-chat/evicted-spend-cases.json").read_text())
PROJECT = json.loads((ROOT / "shared/fixtures" / CASES["reopen"]["project"].removeprefix("fixtures/")).read_text())


class AgentThreadSpendSchemaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        registry, schemas = load_registry()
        cls.validator = Draft202012Validator(schemas["project.schema.json"], registry=registry, format_checker=FormatChecker())

    def errors(self, project):
        return [error.message for error in self.validator.iter_errors(project)][:3]

    def test_v10_project_keeps_its_evicted_spend(self):
        self.assertEqual(PROJECT["schemaVersion"], CASES["reopen"]["schemaVersion"])
        self.assertEqual(PROJECT["agentThread"]["evictedSpend"], CASES["reopen"]["evictedSpend"])
        self.assertEqual(self.errors(PROJECT), [])

    def test_evicted_spend_needs_v10(self):
        older = copy.deepcopy(PROJECT)
        older["schemaVersion"] = 8
        self.assertTrue(self.errors(older))
        del older["agentThread"]["evictedSpend"]
        self.assertEqual(self.errors(older), [])

    def test_evicted_spend_is_a_plain_decimal_string(self):
        for value in CASES["invalidEvictedSpend"]:
            with self.subTest(value=value):
                project = copy.deepcopy(PROJECT)
                project["agentThread"]["evictedSpend"] = value
                self.assertTrue(self.errors(project))


if __name__ == "__main__":
    unittest.main()
