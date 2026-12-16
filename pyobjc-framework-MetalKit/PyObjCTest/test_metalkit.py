from PyObjCTools.TestSupport import TestCase

import MetalKit


class TestCallableMetadata(TestCase):
    def test_callable_metadata_is_sane(self):
        self.assertCallableMetadataIsSane(
            MetalKit,
            exclude_attrs=(
                "CDXController",
                "CardDAVSource",
            ),
        )
