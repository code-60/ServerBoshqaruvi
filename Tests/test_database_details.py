"""No live database. mysql --batch replies for the read-only details sheet."""
import unittest
from unittest.mock import patch

from ServerBoshqaruvi import Hosting as panel


class DatabaseDetailsTests(unittest.TestCase):
    def test_details_keep_unicode_identifiers_and_group_grants(self):
        table = "Заказы\t2026"
        user = "'reporter'@'localhost'"
        rows = [table.encode().hex() + "\tBASE TABLE\t262144", "76\tVIEW\t0"]
        rights = [user.encode().hex() + suffix for suffix in ("\tINSERT\tNO", "\tSELECT\tYES")]
        with patch.object(panel, "sql", side_effect=[[], rows, rights]) as sql:
            result = panel.handle(dict(action="tables", name="studio_db"))
        self.assertEqual(result["tables"], [dict(name=table, view=False, size=262144),
                                            dict(name="v", view=True, size=0)])
        self.assertEqual(result["accounts"], [dict(name=user, privileges=["INSERT", "SELECT"], grantable=True)])
        self.assertFalse(result["moreTables"] or result["moreGrants"])
        for call in sql.call_args_list[1:]:
            self.assertIn("='studio_db'", call.args[0])
            self.assertNotIn(" LIKE ", call.args[0])

    def test_limits_are_visible(self):
        with patch.object(panel, "sql", side_effect=[[], ["61\tBASE TABLE\t1"] * 2001, ["62\tSELECT\tNO"] * 5001]):
            result = panel.database_details("studio")
        self.assertTrue(result["moreTables"] and result["moreGrants"])
        self.assertEqual(len(result["tables"]), 2000)

    def test_empty(self):
        with patch.object(panel, "sql", return_value=[]):
            result = panel.database_details("studio")
        self.assertEqual(result["tables"], [])
        self.assertEqual(result["accounts"], [])


if __name__ == "__main__":
    unittest.main()
