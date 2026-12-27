import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import build_dotnet


class DirectoryImports(unittest.TestCase):
    def imports(self, folder):
        listdir = os.listdir
        build_dotnet.directory_imports.cache_clear()
        self.addCleanup(build_dotnet.directory_imports.cache_clear)
        with mock.patch.object(build_dotnet.os, 'listdir', lambda path: listdir(path) if path == folder else []):
            return build_dotnet.directory_imports(folder)

    def imports_file(self, name, text):
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / name).write_text(text)
            return self.imports(Path(folder))

    def test_only_analyzer_settings_keep_the_parallel_build(self):
        props = '<Project><PropertyGroup>{}</PropertyGroup></Project>'
        self.assertFalse(self.imports_file('Directory.Build.props', props.format('<AnalysisLevel>latest</AnalysisLevel>')))
        self.assertTrue(self.imports_file('Directory.Build.props', props.format('<OutputPath>bin</OutputPath>')))
        self.assertTrue(self.imports_file('Directory.Build.targets', '<Project Sdk="Other" />'))
        self.assertTrue(self.imports_file('Directory.Build.rsp', '-m:1'))

    def test_a_file_that_cannot_be_decoded_builds_serially(self):
        for encoding in ('unknown', 'utf-32'):
            text = f'<?xml version="1.0" encoding="{encoding}"?><Project />'
            with self.subTest(encoding), tempfile.TemporaryDirectory() as folder:
                self.assertTrue(self.imports_file('Directory.Build.props', text))
                (Path(folder) / 'App.csproj').write_text(text)
                with mock.patch.object(build_dotnet, 'ROOT', Path(folder)):
                    self.assertEqual(build_dotnet.plan(['App.csproj'])[:2], ([], ['App.csproj']))

    def test_the_repository_adds_nothing_that_blocks_the_parallel_build(self):
        self.assertFalse(self.imports(build_dotnet.ROOT))


if __name__ == '__main__':
    unittest.main()
