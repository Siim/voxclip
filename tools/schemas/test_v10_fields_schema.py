#!/usr/bin/env python3
"""Schema checks for the v10 step (ADR-R61) against shared/fixtures/agent-chat/v10-cases.json.

Each case keeps some v10 fields and v9 recording notes of the golden project and removes the rest. The schema admits the
result at each version from the one the writer picks for it (`writes`) on, as both Cores' readers do: at v9 only when no v10
field is left."""
import copy
import json
import pathlib
import sys
import unittest

sys.dont_write_bytecode = True

from jsonschema import Draft202012Validator, FormatChecker
from validate import load_registry

ROOT = pathlib.Path(__file__).resolve().parents[2]
CASES = json.loads((ROOT / "shared/fixtures/agent-chat/v10-cases.json").read_text())


def variant(case, version, cases=CASES):
    project = json.loads((ROOT / "shared/fixtures" / cases["project"]).read_text())
    project["schemaVersion"] = version
    for name, pointer in cases["fields"].items():
        if name in case["keep"]:
            continue
        keys = pointer.split("/")[1:]
        parent = project
        for key in keys[:-1]:
            parent = parent[int(key)] if isinstance(parent, list) else parent[key]
        del parent[int(keys[-1]) if isinstance(parent, list) else keys[-1]]
    return project


class V10FieldsSchemaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        registry, schemas = load_registry()
        cls.validator = Draft202012Validator(schemas["project.schema.json"], registry=registry, format_checker=FormatChecker())

    def test_cases(self):
        for case in CASES["cases"]:
            for version in (CASES["previous"], CASES["version"]):
                with self.subTest(case=case["name"], version=version):
                    valid = not list(self.validator.iter_errors(variant(case, version)))
                    self.assertEqual(valid, case["writes"] <= version)

    def test_noncanonical_aims_are_outside_the_schema(self):
        # Mark fields belong on mark aims only. The apps still read a clip aim another producer left with them and keep the
        # file at v10, but the schema never describes it.
        noncanonical = CASES["noncanonical"]
        for case in noncanonical["cases"]:
            for version in (CASES["previous"], CASES["version"]):
                with self.subTest(case=case["name"], version=version):
                    self.assertTrue(list(self.validator.iter_errors(variant(case, version, noncanonical))))

    def test_malformed_version_sets_are_outside_the_schema(self):
        # The set is modelled whole (#114 S7): A, B, then C in order, and a chosen version from the set, both or neither.
        malformed = CASES["malformed"]
        for case in malformed["cases"]:
            if not case.get("schema", True):
                continue
            with self.subTest(case=case["name"]):
                project = json.loads((ROOT / "shared/fixtures" / malformed["project"]).read_text())
                for pointer in case["remove"]:
                    parent, key = locate(project, pointer)
                    del parent[key]
                for pointer, value in case["set"].items():
                    parent, key = locate(project, pointer)
                    parent[key] = value
                self.assertTrue(list(self.validator.iter_errors(project)))


def locate(project, pointer):
    keys = pointer.split("/")[1:]
    parent = project
    for key in keys[:-1]:
        parent = parent[int(key)] if isinstance(parent, list) else parent[key]
    return parent, int(keys[-1]) if isinstance(parent, list) else keys[-1]


if __name__ == "__main__":
    unittest.main()
