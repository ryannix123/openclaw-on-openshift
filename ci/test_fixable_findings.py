#!/usr/bin/env python3
"""Tests for ci/fixable-findings.py. Run: python3 ci/test_fixable_findings.py"""
import importlib.util
import json
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("ff", os.path.join(HERE, "fixable-findings.py"))
ff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ff)


def match(name, version, kind, vid, sev, state, fixed=(), path="/x"):
    return {
        "vulnerability": {"id": vid, "severity": sev,
                          "fix": {"state": state, "versions": list(fixed)}},
        "artifact": {"name": name, "version": version, "type": kind,
                     "locations": [{"path": path}]},
    }


class FixableFindings(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()

    def scan(self, fname, matches):
        p = os.path.join(self.dir, fname)
        with open(p, "w") as fh:
            json.dump({"matches": matches}, fh)
        return p

    def test_keeps_only_fixable_high_and_critical(self):
        p = self.scan("scan-ubi10-amd64.json", [
            match("tar", "7.5.22", "npm", "GHSA-1", "High", "fixed", ["8.0.0"],
                  "/usr/local/lib/node_modules/npm/node_modules/tar/package.json"),
            match("nodejs24", "24.24.0", "rpm", "CVE-1", "High", "not-fixed"),
            match("vim-minimal", "9.1", "rpm", "CVE-2", "High", "wont-fix"),
            match("lodash", "4.0.0", "npm", "GHSA-2", "Medium", "fixed", ["4.17.21"]),
        ])
        rows = ff.collect([p])
        self.assertEqual(list(rows), [("tar", "7.5.22", "npm")])
        self.assertIn("npm@latest", rows[("tar", "7.5.22", "npm")]["owner"])

    def test_merges_arches_and_images_and_names_owner(self):
        a = self.scan("scan-ubi10-amd64.json", [
            match("domutils", "2.8.0", "npm", "GHSA-a", "High", "fixed", ["4.1.0"],
                  "/app/node_modules/domutils/package.json")])
        b = self.scan("scan-ubi10-arm64.json", [
            match("domutils", "2.8.0", "npm", "GHSA-b", "High", "fixed", ["4.1.0"],
                  "/app/node_modules/domutils/package.json")])
        c = self.scan("scan-hummingbird-amd64.json", [
            match("expat", "2.7.3", "rpm", "CVE-9", "Critical", "fixed", ["2.7.4"])])
        rows = ff.collect([a, b, c])
        dom = rows[("domutils", "2.8.0", "npm")]
        self.assertEqual(dom["ids"], {"GHSA-a", "GHSA-b"})
        self.assertEqual(dom["images"], {"ubi10"})
        self.assertIn("Upstream", dom["owner"])
        self.assertEqual(rows[("expat", "2.7.3", "rpm")]["images"], {"hummingbird"})
        body = ff.render(rows)
        self.assertIn("| Critical |", body)
        self.assertIn("`domutils` (npm)", body)

    def test_fingerprint_is_stable_and_changes_with_the_set(self):
        a = self.scan("scan-hummingbird-amd64.json", [
            match("cross-spawn", "7.0.6", "npm", "GHSA-x", "High", "fixed", ["7.1.0"])])
        r1 = ff.collect([a])
        self.assertEqual(ff.fingerprint(r1), ff.fingerprint(ff.collect([a])))
        b = self.scan("scan-hummingbird-arm64.json", [
            match("cross-spawn", "7.0.6", "npm", "GHSA-y", "High", "fixed", ["7.1.0"])])
        self.assertNotEqual(ff.fingerprint(r1), ff.fingerprint(ff.collect([a, b])))

    def test_empty_and_unreadable(self):
        bad = os.path.join(self.dir, "scan-arm64.json")
        with open(bad, "w") as fh:
            fh.write("{not json")
        self.assertEqual(ff.render(ff.collect([bad])), "")

    def test_node_binary_owner(self):
        p = self.scan("scan-ubi10-amd64.json", [
            match("node", "24.22.1", "binary", "CVE-2026-143941", "High", "fixed", ["24.24.0"],
                  "/usr/local/bin/node")])
        self.assertIn("Node.js release", ff.collect([p])[("node", "24.22.1", "binary")]["owner"])

    def test_image_names(self):
        self.assertEqual(ff.image_of("x/scan-ubi10-amd64.json"), "ubi10 (amd64)")
        self.assertEqual(ff.image_of("scan-hummingbird-arm64.json"), "hummingbird (arm64)")


if __name__ == "__main__":
    unittest.main()
