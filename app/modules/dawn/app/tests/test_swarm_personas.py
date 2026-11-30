import unittest

from app.services.swarm import _flatten


class PersonaInterpolationTests(unittest.TestCase):
    """Persona lines must never surface raw {placeholders}."""

    def test_supplied_values_are_interpolated(self):
        self.assertEqual(
            _flatten("{name} on the wire. NetBIOS and pipes are mine.", name="Rook"),
            "Rook on the wire. NetBIOS and pipes are mine.")

    def test_dawn_assignment_line(self):
        out = _flatten("{name} - {service} on {port} is yours. Stay sharp.",
                       name="Bishop", service="netbios-ssn", port=445)
        self.assertEqual(out, "Bishop - netbios-ssn on 445 is yours. Stay sharp.")

    def test_missing_values_fall_back_to_readable_text(self):
        out = _flatten("{name} online. Port {port} is a web app.")
        self.assertNotIn("{", out)
        self.assertNotIn("}", out)
        self.assertIn("A bot", out)

    def test_unknown_placeholder_is_dropped_not_leaked(self):
        out = _flatten("{unknown_key} should not leak braces")
        self.assertNotIn("{", out)
        self.assertNotIn("}", out)

    def test_template_without_placeholders_is_unchanged(self):
        self.assertEqual(_flatten("plain persona line", name="Rook"), "plain persona line")

    def test_no_case_leaks_braces(self):
        templates = [
            "{name} is on {service}:{port} for {target}",
            "{count} services, {based_on}",
            "{module} failed on {port}",
            "peer {peer} reports {module}",
        ]
        contexts = [{}, dict(name="Rook"), dict(name="Rook", service="ssh", port=22,
                                                target="1.2.3.4", count=2,
                                                based_on=[1], module="m", peer="Vex")]
        for template in templates:
            for ctx in contexts:
                out = _flatten(template, **ctx)
                self.assertNotIn("{", out, template)
                self.assertNotIn("}", out, template)


if __name__ == "__main__":
    unittest.main()