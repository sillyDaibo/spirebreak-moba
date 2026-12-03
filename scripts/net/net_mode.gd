class_name NetMode
extends RefCounted
## How an Arena is driven: local single-player, authoritative server or remote client.
## The mode is read-only by convention: set it before the match enters the tree.

enum Mode { LOCAL = 0, SERVER = 1, CLIENT = 2 }
