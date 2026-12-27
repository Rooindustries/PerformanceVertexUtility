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
        self.assertFalse(self.imports('Directory.Build.props', props.format('<AnalysisLevel>latest</AnalysisLevel>')))
        self.assertTrue(self.imports('Directory.Build.props', props.format('<OutputPath>bin</OutputPath>')))
        self.assertTrue(self.imports('Directory.Build.targets', '<Project Sdk="Other" />'))
        self.assertTrue(self.imports('Directory.Build.rsp', '-m:1'))

    def test_the_repository_builds_in_parallel(self):
        self.assertFalse(build_dotnet.directory_imports(build_dotnet.ROOT))


if __name__ == '__main__':
    unittest.main()
