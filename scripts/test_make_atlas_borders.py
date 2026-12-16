import struct
import unittest

import make_atlas_borders as borders


def square(size, lon=0.0, lat=0.0):
    return [(lon, lat), (lon + size, lat), (lon + size, lat + size), (lon, lat + size), (lon, lat)]


class SimplifyTests(unittest.TestCase):
    def test_points_within_the_tolerance_are_dropped(self):
        ring = [(0, 0), (0.5, 0.00001), (1, 0), (1, 1), (0, 1), (0, 0)]
        self.assertEqual(borders.simplify(ring, 0.001), [(0, 0), (1, 0), (1, 1), (0, 1), (0, 0)])

    def test_corners_are_kept(self):
        self.assertEqual(borders.simplify(square(1), 0.001), square(1))


class PackTests(unittest.TestCase):
    def feature(self, name, rings, **properties):
        return {"properties": {"NAME": name, "name": name, **properties},
                "geometry": {"type": "Polygon", "coordinates": rings}}

    def test_countries_and_only_us_states_are_packed(self):
        countries = {"features": [self.feature("Atlantis", [square(1)])]}
        states = {"features": [self.feature("Ohio", [square(1, -83, 40)], iso_a2="US"),
                               self.feature("Ontario", [square(1, -80, 45)], iso_a2="CA")]}
        data = borders.pack(countries, states)
        self.assertEqual(data[:4], b"FWB1")
        self.assertEqual(struct.unpack_from("<I", data, 4)[0], 2)
        self.assertIn(b"Atlantis", data)
        self.assertIn(b"Ohio", data)
        self.assertNotIn(b"Ontario", data)

    def test_rings_too_small_to_see_are_left_out(self):
        country = self.feature("Archipelago", [square(10), square(0.001, 20, 20)])
        data = borders.pack({"features": [country]}, {"features": []})
        offset = 8 + 2 + len(b"Archipelago")
        self.assertEqual(struct.unpack_from("<I", data, offset)[0], 1)

    def test_points_are_hundred_thousandths_of_a_degree(self):
        data = borders.pack({"features": [self.feature("A", [square(1, 7.5, 43.25)])]}, {"features": []})
        offset = 8 + 2 + 1 + 4 + 4
        self.assertEqual(struct.unpack_from("<2i", data, offset), (750_000, 4_325_000))


if __name__ == "__main__":
    unittest.main()
