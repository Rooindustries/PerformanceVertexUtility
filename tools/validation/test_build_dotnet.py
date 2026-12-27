from pathlib import Path
import tempfile
import unittest

import build_dotnet


class DirectoryImports(unittest.TestCase):
    def imports(self, name, text):
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / name).write_text(text)
            return build_dotnet.directory_imports(Path(folder))

    def test_only_analyzer_settings_keep_the_parallel_build(self):
        props = '<Project><PropertyGroup>{}</PropertyGroup></Project>'
        self.assertEqual(self.imports('Directory.Build.props', props.format('<AnalysisLevel>latest</AnalysisLevel>')), build_dotnet.directory_imports(Path(tempfile.gettempdir())))
        self.assertTrue(self.imports('Directory.Build.props', props.format('<OutputPath>bin</OutputPath>')))
        self.assertTrue(self.imports('Directory.Build.targets', '<Project Sdk="Other" />'))
        self.assertTrue(self.imports('Directory.Build.rsp', '-m:1'))

    def test_the_repository_adds_nothing_that_blocks_the_parallel_build(self):
        self.assertEqual(build_dotnet.directory_imports(build_dotnet.ROOT), build_dotnet.directory_imports(build_dotnet.ROOT.parent))


if __name__ == '__main__':
    unittest.main()
