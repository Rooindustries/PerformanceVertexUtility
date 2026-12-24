import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/catalogs'))
import compile_tweak_presentation as compiler
import setting_texts


class SettingTextChecks(unittest.TestCase):
    def quotes(self, text):
        option = lambda name: {'id': name, 'name': name, 'changes': [{}]}
        settings = [{'id': 'fixture', 'name': 'Fixture', 'options': [option('User chooses'), option('Remove this override')]},
                    {'id': 'other', 'name': 'Fast Startup', 'options': [option('Blocked')]}]
        compiler.check_quotes({'settings': settings}, {'fixture': {'description': text}, 'other': {}})

    def test_quoted_choices_exist_in_every_quote_style(self):
        for name in ('User chooses', 'Use Windows default'):
            for opened, closed in ('""', '“”', "''", '‘’'):
                self.quotes(f"It's Windows' own. {opened}{name}{closed} doesn't change that.")
                for wrong in ('No such choice', 'Remove this override', 'Blocked'):
                    with self.subTest(wrong=wrong, quote=opened), self.assertRaisesRegex(ValueError, wrong):
                        self.quotes(f'{opened}{wrong}{closed} leaves it.')

    def test_another_setting_is_quoted_only_as_a_requirement(self):
        self.quotes('It only works with "Fast Startup" on.')
        with self.assertRaisesRegex(ValueError, 'Fast Startup'):
            self.quotes('"Fast Startup" leaves your own choice as it is.')

    def test_own_testing_never_meets_the_untested_caution(self):
        name = 'Multi-Plane Overlay (MPO): Overlay Test Mode'
        kept = setting_texts.TEXTS[name]
        try:
            for claim in ('In our testing it was fine.', 'We tested both.', 'Tested by Roo Industries.'):
                setting_texts.TEXTS[name] = claim
                with self.subTest(claim=claim), self.assertRaisesRegex(ValueError, 'our own testing'):
                    compiler.compile_presentation()
        finally:
            setting_texts.TEXTS[name] = kept

    def test_the_app_ships_the_compiled_texts(self):
        self.assertEqual(json.loads(compiler.OUTPUT.read_text(encoding='utf-8')), compiler.compile_presentation())


if __name__ == '__main__':
    unittest.main()
