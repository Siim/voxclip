#!/usr/bin/env python3
"""Schema checks for the v11 step (ADR-R64) against shared/fixtures/scenes/v11-cases.json.

Each case keeps some scene, generated-sound and v10 fields of the golden project and removes the rest. The schema admits the
result at each version from the one the writer picks for it (`writes`) on, as both Cores' readers do: at v10 only when no v11
field is left. The malformed scenes and sounds the schema can describe are outside it; the rest (one scene per clip, unique
ids, the clip exists, an item's length beside its sound's, the variant's weight, its numbers and depth) are runtime rules
the Cores' tests replay. The accepted ones are inside it."""
import copy
import json
import pathlib
import sys
import unittest

sys.dont_write_bytecode = True

from jsonschema import Draft202012Validator, FormatChecker
from validate import load_registry

ROOT = pathlib.Path(__file__).resolve().parents[2]
CASES = json.loads((ROOT / "shared/fixtures/scenes/v11-cases.json").read_text())
# Rules only the apps check: they need more than one field at a time.
RUNTIME_ONLY = {
    "a second scene for one clip", "two scenes with one id", "a scene of a clip that does not exist", "a duplicate beat id",
    "a generated length other than the sound's", "a tick in an item longer than 0.05 s",
    # Every number and level of a variant's free-form data (review 4b, 17): the Cores walk it.
    "a whole number past the integers a double keeps", "minus 2^53 in a variant", "2^53 inside a variant's beat",
    "a variant nested 33 levels", "a huge whole number in a variant",
}


def golden():
    return json.loads((ROOT / "shared/fixtures" / CASES["project"]).read_text())


def locate(project, pointer):
    keys = pointer.split("/")[1:]
    parent = project
    for key in keys[:-1]:
        parent = parent[int(key)] if isinstance(parent, list) else parent[key]
    return parent, int(keys[-1]) if isinstance(parent, list) else keys[-1]


def variant(case, version):
    project = golden()
    project["schemaVersion"] = version
    for name, pointer in CASES["fields"].items():
        if name in case["keep"]:
            continue
        parent, key = locate(project, pointer)
        del parent[key]
    return project


class V11FieldsSchemaTests(unittest.TestCase):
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

    def test_malformed_scenes_and_sounds_are_outside_the_schema(self):
        for case in CASES["malformed"]["cases"]:
            if case["name"] in RUNTIME_ONLY:
                continue
            with self.subTest(case=case["name"]):
                project = golden()
                for pointer in case["remove"]:
                    parent, key = locate(project, pointer)
                    del parent[key]
                for pointer, value in case["set"].items():
                    parent, key = locate(project, pointer)
                    if isinstance(parent, list) and key == len(parent):
                        parent.append(copy.deepcopy(value))
                    else:
                        parent[key] = copy.deepcopy(value)
                self.assertTrue(list(self.validator.iter_errors(project)))

    def test_accepted_scenes_and_sounds_are_inside_the_schema(self):
        for case in CASES["accepted"]["cases"]:
            with self.subTest(case=case["name"]):
                project = golden()
                for pointer in case["remove"]:
                    parent, key = locate(project, pointer)
                    del parent[key]
                for pointer, value in case["set"].items():
                    parent, key = locate(project, pointer)
                    parent[key] = copy.deepcopy(value)
                self.assertFalse(list(self.validator.iter_errors(project)))

    def test_shortened_legacy_titles_are_inside_the_schema(self):
        # What both readers save after shortening an older file's long bundled title (review of 6c, finding 2).
        for case in CASES["legacyTitles"]["cases"]:
            with self.subTest(case=case["name"]):
                project = golden()
                for pointer in case["remove"]:
                    parent, key = locate(project, pointer)
                    del parent[key]
                for pointer, value in case["set"].items():
                    parent, key = locate(project, pointer)
                    parent[key] = copy.deepcopy(value)
                parent, key = locate(project, "/clipEffects/0/sound/title")
                parent[key] = case["title"]
                self.assertFalse(list(self.validator.iter_errors(project)))

    def test_the_heaviest_variant_is_inside_the_schema(self):
        heaviest = CASES["heaviestVariant"]
        project = golden()
        parent, key = locate(project, heaviest["pointer"])
        parent[key] = {heaviest["key"]: heaviest["char"] * heaviest["length"]}
        self.assertFalse(list(self.validator.iter_errors(project)))

    def test_the_kept_variant_is_inside_the_schema(self):
        kept = CASES["keptVariant"]
        project = golden()
        parent, key = locate(project, kept["pointer"])
        parent[key] = copy.deepcopy(kept["value"])
        self.assertFalse(list(self.validator.iter_errors(project)))


if __name__ == "__main__":
    unittest.main()
