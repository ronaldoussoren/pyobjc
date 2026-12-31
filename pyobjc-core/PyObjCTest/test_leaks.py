"""
Check if we manage retainCounts correctly.
"""

import gc

import objc
from PyObjCTest.fnd import NSMutableArray, NSObject
from PyObjCTools.TestSupport import TestCase
from objc import super  # noqa: A004

LeaksDel = 0


class LeaksClass(NSObject):
    def init(self):
        self = objc.super(LeaksClass, self).init()
        return self

    def __del__(self):
        global LeaksDel

        LeaksDel = 1


class SlottedClass(NSObject):
    __slots__ = ("slot1",)

    def init(self):
        self = super().init()
        self.slot1 = LeaksClass.alloc().init()
        return self


class MemberClass(NSObject):
    def init(self):
        self = super().init()
        self.slot1 = LeaksClass.alloc().init()
        return self


class TestRetains(TestCase):
    def testPyClass(self):
        global LeaksDel

        LeaksDel = 0
        self.assertEqual(LeaksDel, 0)

        o = LeaksClass.alloc().init()
        self.assertIsNotNone(o)
        self.assertEqual(LeaksDel, 0)
        del o
        self.assertEqual(LeaksDel, 1)

    def testOCClass1(self):
        global LeaksDel

        LeaksDel = 0
        self.assertEqual(LeaksDel, 0)
        with objc.autorelease_pool():
            c = NSMutableArray.arrayWithArray_([LeaksClass.alloc().init()])

        with objc.autorelease_pool():
            self.assertIsNotNone(c)
            self.assertEqual(LeaksDel, 0)
            del c
        self.assertEqual(LeaksDel, 1)

    def testOCClass2(self):
        global LeaksDel

        LeaksDel = 0
        self.assertEqual(LeaksDel, 0)
        with objc.autorelease_pool():
            c = NSMutableArray.alloc()
            c = c.initWithArray_([LeaksClass.alloc().init()])

        with objc.autorelease_pool():
            self.assertIsNotNone(c)
            self.assertEqual(LeaksDel, 0)
            del c
        self.assertEqual(LeaksDel, 1)

    def testSlots(self):
        global LeaksDel

        LeaksDel = 0
        with objc.autorelease_pool():
            o = SlottedClass.alloc().init()
            self.assertEqual(LeaksDel, 0)
            del o
        self.assertEqual(LeaksDel, 1)

    def testMembers(self):
        global LeaksDel

        LeaksDel = 0
        with objc.autorelease_pool():
            o = MemberClass.alloc().init()
            self.assertEqual(LeaksDel, 0)
            del o
        gc.collect()
        self.assertEqual(LeaksDel, 1)
