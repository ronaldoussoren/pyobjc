=================
Testing for leaks
=================

Both pyobjc-core and the various framework bindings have a ``Makefile`` target
named ``leaks`` to run the test suite and print out a ``leaks(1)`` report
afterwards.

The output of this is not clean due to a number of tests leaving garbage around,
especially tests that raise Objective-C exceptions in places where Apple's code
doesn't expect those.

Find the root cause of leaks is easier when ``pyobjc-core`` was build without
LTO and without optimizations, one way to do this:

.. sourcecode:: shell

   $ cd .../pyobjc-core
   $ pip install -e .
   $ rm -rf build dist
   $ python setup.py build_ext --inplace --no-lto --no-optimize

This will give a clearer indication of what code actually performed the allocations,
with the default build inlining can cause confusing results.

.. note:: The leaks output is currently not as clean as I'd like, although
          most if not all leaks appear to be harmless.
