=======================
Coding style for PyObjC
=======================

Introduction
------------

This document describes the coding style for PyObjC.  Please use this style for
new code and try apply this style to existing code while working on it.

The management summary: 4-space indents in Python code, 1-TAB indents in C
code.

Python code
-----------

The coding style for core Python is used (see :pep:`8`).  For consistency with
Cocoa we use mixed-case identifiers (like ``lookUpClass``).

PyObjC extensions to Apple frameworks should be clearly marked as such,
preferably by prefixing names with ``PyObjC`` or ``pyobjc``.  This should make
it clear to users where they should look for documentation of an item: The
Apple documentation or ours.

The ``setup.py`` for a framework wrapper should defer most work to
``pyobjc_setup.py``, like so:

.. code-block:: python

   from pyobjc_setup import setup

   setup(
      name='pyobjc-framework-AddressBook',
      version="2.3"
      description = "Wrappers for the framework AddressBook on macOS",
      packages = [ "AddressBook" ],
      install_requires = [
          'pyobjc-core>=2.3b1',
          'pyobjc-framework-Cocoa>=2.3b1',
      ],
   )

The framework wrappers do *not* include a copy of ``pyobjc-api.h``, but
dynamically fetch that at build time.

C code
------

The coding style for core Python is used (see :pep:`7`).  We use ``PyObjC``
instead of ``Py`` as the prefix for globally visible symbols.

.. note::

   Currently indentation is done using tabs instead of spaces, I'm slowly migrating
   code to use spaces for indentation.

All (Objective-)C files in ``Modules/objc/`` should include ``"pyobjc.h"`` as
their first include.  The (Objective-)C files in the wrappers for frameworks
should include ``"pyobjc-api.h"`` and should not use other headers files from
``pyobjc-core``.

* Use Py_CLEAR to set fields in data structure to NULL instead of using Py_DECREF

* Use SET_FIELD or SET_FIELD_INCREF to set the value of a field in a data structure,
  instead of trying to manage the retain count manually.

  Both this and the previous item can avoid hard crashes when the DECREF of the
  current value causes a callback that accesses the same field before it is set
  to NULL.

* Use C99 style struct initialization (at least for larger structs). This
  makes the code easier to read, and the compiler will warn when you use
  the wrong field names.

Documentation
-------------

All items exported by the objc module and all PyObjC extensions to Apple
frameworks (the AppKit and Foundation modules) should be documented using
docstrings.
