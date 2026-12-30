# defmt: Deferred formatting for Zig

Deferred formatting is a technique where an application serializes a format
string ID and it's arguments to an external program which executes the
formatting code. This is especially useful in an embedded context as it:

- Cuts down binary size by omitting formatting code.
- Reduces log bandwidth on a communication channel.

NOTE: The caveats are:

- The printer program must be passed the same binary that is used for the application.
- The binary needs debug info. For Windows that means a PDB file is passed, not
  the exe.

## Support

This package supports applications that are compiled/linked to:

- ELF
- Mach-O
- COFF
