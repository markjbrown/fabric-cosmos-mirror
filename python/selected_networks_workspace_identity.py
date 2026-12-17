"""Prepared Selected networks + Workspace Identity cloud connection."""
from network import SelectedNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(SelectedNetwork(), __doc__)
