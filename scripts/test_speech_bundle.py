from pathlib import Path
import runpy
import unittest


class SpeechBundleTests(unittest.TestCase):
    def test_pinned_release_includes_irodori_v5_mf_and_matching_notices(self):
        root = Path(__file__).resolve().parents[1]
        release = runpy.run_path(str(root / "scripts/bundle-speech-cpp.py"))
        version = release["VERSION"]
        self.assertGreaterEqual(tuple(map(int, version.split("."))), (0, 16, 0))
        notices = (root / "Forblaze/Resources/ThirdParty/speech-cpp-licenses.txt").read_text()
        self.assertTrue(notices.startswith(f"speech.cpp v{version}\n"))
        for url in notices.splitlines():
            if "githubusercontent.com/nyosegawa/speech.cpp/" in url:
                self.assertIn(f"/v{version}/", url)
