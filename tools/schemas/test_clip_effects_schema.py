#!/usr/bin/env python3
"""Schema-only clip-effects wire regressions (doc/spec/ai.md section 18.2); runtime-only cases run in Swift and C#."""
import importlib.util
import json
import pathlib
import subprocess
import sys
import unittest

sys.dont_write_bytecode = True

from jsonschema import Draft202012Validator, FormatChecker
from validate import load_registry

ROOT = pathlib.Path(__file__).resolve().parents[2]
GENERATOR = ROOT / "tools/fixtures/clip-effects/generate_clip_effects.py"
SPEC = importlib.util.spec_from_file_location("clip_effect_fixtures", GENERATOR)
FIXTURES = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(FIXTURES)
NAMES = ["effects-project.voxclip", "effects-wire-cases.json"]


class ClipEffectsSchemaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        registry, schemas = load_registry()
        cls.schema = schemas["project.schema.json"]
        cls.validator = Draft202012Validator(cls.schema, registry=registry, format_checker=FormatChecker())
        cls.project = json.loads((ROOT / "shared/fixtures/clip-effects/effects-project.voxclip").read_text())
        cls.cases = json.loads((ROOT / "shared/fixtures/clip-effects/effects-wire-cases.json").read_text())

    def test_shared_valid_cases(self):
        for case in self.cases["valid"]:
            with self.subTest(case=case["id"]):
                self.validator.validate(FIXTURES.apply_case(self.project, case))

    def test_shared_invalid_cases_distinguish_runtime_invariants(self):
        for case in self.cases["invalid"]:
            with self.subTest(case=case["id"]):
                actual = not list(self.validator.iter_errors(FIXTURES.apply_case(self.project, case)))
                self.assertEqual(case["schemaValid"], actual)

    def test_every_kind_is_in_the_fixture(self):
        kinds = set(self.schema["$defs"]["clipEffect"]["properties"]["kind"]["enum"])
        self.assertEqual(kinds - {"motionTemplate"}, {effect["kind"] for effect in self.project["clipEffects"]})
        for index, vector in enumerate(self.templates()):
            effect = {"id": f"template-{index}", "clipId": None, "kind": vector["kind"],
                      "start": 1, "end": 2, "template": vector["template"]}
            self.validator.validate(dict(self.project, clipEffects=[*self.project['clipEffects'], effect]))

    @staticmethod
    def templates():
        return json.loads((ROOT / "shared/fixtures/clip-effects/motion-template-cases.json").read_text())

    def test_declarative_effects_share_the_schema_with_planner_vocabulary(self):
        plan = json.loads((ROOT / "shared/schemas/clip-plan-effect.schema.json").read_text())
        vectors = json.loads((ROOT / "shared/fixtures/clip-effects/clip-plan-effect-cases.json").read_text())["cases"]
        Draft202012Validator.check_schema(plan)
        registry, _ = load_registry()
        validator = Draft202012Validator(plan, registry=registry)
        for vector in vectors:
            with self.subTest(vector["id"]):
                self.assertEqual(not vector.get("invalid", False), validator.is_valid(vector["entry"]))
        prompt = json.loads((ROOT / "shared/prompts/clip-autopilot.json").read_text())
        offered = prompt["schema"]["properties"]["effects"]["items"]["properties"]["kind"]["enum"]
        templates = self.templates()
        for template in templates:
            validator.validate(template)
        footage = json.loads((ROOT / "shared/fixtures/clip-effects/footage-cases.json").read_text())
        for vector in footage:
            with self.subTest(kind=vector["kind"], reason=vector["reason"]):
                entry = {key: value for key, value in vector.items() if key not in {"duration", "placement", "invalid", "editedLength", "editedFits"}}
                self.assertEqual(not vector.get("invalid", False), validator.is_valid(entry))
        # Blur needs a known source box and is proposed by Agent Chat's timeline tool, not the text-only clip-autopilot prompt.
        self.assertEqual(set(offered) | {"blur"}, {vector["entry"]["kind"] for vector in vectors if "placement" in vector}
                         | {vector["kind"] for vector in footage if vector.get("placement")}
                         | {template["kind"] for template in templates})
        self.assertEqual(set(plan["properties"]["kind"]["enum"]),
                         {vector["entry"]["kind"] for vector in vectors} | {vector["kind"] for vector in footage}
                         | {template["kind"] for template in templates})

    def test_companion_media_from_v4_and_fades_from_v6(self):
        vectors = json.loads((ROOT / "shared/fixtures/clip-effects/footage-project-cases.json").read_text())
        media = {"source": {**self.project["media"]["source"], "recordingHash": vectors["recordingHash"]},
                 "additionalSources": [vectors["companion"]], "footage": vectors["valid"]}
        self.validator.validate({**self.project, "media": media})
        edited = {**media, "footage": [*vectors["valid"], *vectors["v6Valid"]]}
        self.assertFalse(self.validator.is_valid({**self.project, "media": edited}))
        self.validator.validate({**self.project, "schemaVersion": 6, "media": edited})
        for placement in vectors["v6Invalid"]:
            schema_checks = placement["id"] in {"negative-fade", "long-fade", "null-fade"}
            self.assertEqual(not schema_checks, self.validator.is_valid({**self.project, "schemaVersion": 6,
                "media": {**edited, "footage": [*edited["footage"], placement]}}))
        legacy = {key: value for key, value in self.project.items() if key != "clipEffects"}
        legacy["schemaVersion"] = 3
        self.validator.validate(legacy)
        for fields in ({"source": media["source"]}, {"additionalSources": media["additionalSources"]}, {"footage": media["footage"]}):
            with self.subTest(fields=list(fields)):
                self.assertFalse(self.validator.is_valid({**legacy, "media": {**legacy["media"], **fields}}))

    def test_library_sounds_never_accept_noncommercial_no_derivatives_or_share_alike(self):
        licenses = self.schema["$defs"]["clipEffectLibrarySound"]["properties"]["license"]["enum"]
        self.assertEqual(["cc0", "by", "pdm"], licenses)

    def test_generators_are_idempotent(self):
        schema = (ROOT / "shared/schemas/project.schema.json").read_bytes()
        plan = (ROOT / "shared/schemas/clip-plan-effect.schema.json").read_bytes()
        fixtures = [(ROOT / "shared/fixtures/clip-effects" / name).read_bytes() for name in NAMES]
        subprocess.run([sys.executable, str(ROOT / "tools/schemas/generate_music_schema.py")], check=True)
        subprocess.run([sys.executable, str(ROOT / "tools/schemas/generate_clip_effects_schema.py")], check=True)
        subprocess.run([sys.executable, str(ROOT / "tools/schemas/generate_timeline_edit_schema.py")], check=True)
        subprocess.run([sys.executable, str(GENERATOR)], check=True)
        self.assertEqual(schema, (ROOT / "shared/schemas/project.schema.json").read_bytes())
        self.assertEqual(plan, (ROOT / "shared/schemas/clip-plan-effect.schema.json").read_bytes())
        self.assertEqual(fixtures, [(ROOT / "shared/fixtures/clip-effects" / name).read_bytes() for name in NAMES])


if __name__ == "__main__":
    unittest.main()
