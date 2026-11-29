#!/usr/bin/env python3
"""BindlessLocalMemory puts back the c[2] words of a buffer-texture handle spilled to thread-local memory (upstream NXNative fb7c1a308, Hogwarts Legacy): the C# fixture in
bindless_local_memory/ builds the IR blocks and runs the pass from the vendored Ryujinx sources (spill chains, joins, an aliasing store, a call, a different handle, an uninitialized
path). Needs the .NET SDK 10 or newer, as the other translator fixtures do."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


class BindlessLocalMemory(unittest.TestCase):
    @classmethod
    def run_checked(cls, command):
        result = subprocess.run(command, capture_output=True, text=True, timeout=300)
        if result.returncode:
            raise AssertionError(f'{command!r}\n{result.stdout}\n{result.stderr}')
        return result.stdout

    @classmethod
    def setUpClass(cls):
        cls.dotnet = shutil.which(os.environ.get('DMSH_TEST_DOTNET', 'dotnet'))
        if not cls.dotnet:
            raise unittest.SkipTest('needs .NET SDK10+')
        major = cls.run_checked([cls.dotnet, '--version']).strip().split('.')[0]
        if not major.isdigit() or int(major) < 10:
            raise unittest.SkipTest('needs .NET SDK10 or newer')
        cls.tmp = tempfile.TemporaryDirectory(prefix='dm-bindless-local-')
        cls.addClassCleanup(cls.tmp.cleanup)
        work = Path(cls.tmp.name)
        command = [cls.dotnet, 'build', str(HERE / 'bindless_local_memory/BindlessLocalMemory.csproj'), '-c', 'Release',
                   '--disable-build-servers', '-p:UseSharedCompilation=false',
                   '--artifacts-path', str(work / 'artifacts'), '-o', str(work / 'bin')]
        if os.environ.get('DMSH_TEST_RYU_SRC'):
            command.append('-p:RyuSrc=' + str(Path(os.environ['DMSH_TEST_RYU_SRC']).resolve()))
        cls.run_checked(command)
        cls.out = subprocess.run([cls.dotnet, str(work / 'bin/BindlessLocalMemory.dll')], capture_output=True, text=True, timeout=90)

    def test_spilled_handles(self):
        self.assertEqual(self.out.returncode, 0, self.out.stdout + self.out.stderr)
        self.assertIn('Bindless local-memory tests passed', self.out.stdout)


if __name__ == '__main__':
    unittest.main()
