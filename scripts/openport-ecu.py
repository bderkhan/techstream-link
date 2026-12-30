"""The ECU behind the simulated OpenPort cable in check-j2534.sh: one CAN frame in, at most one out.
Answers on 7E8, the only address that simulator knows."""


class ECU:
    ANSWERS = {
        "023e00": "027e00",                # tester present
        "0322f181": "100862f18153494d",    # calibration ID SIM01, first of two frames
        "300000": "213031",                # after our go-ahead: the rest
        "10082e2301010203": "300000",      # a long write: go on
        "210405": "036e2301",              # its last frame: written
        "0322ffff": "037f2231",            # unknown data ID
    }

    def __init__(self, image, log=None):
        self.answers = {bytes.fromhex(k).ljust(8, b"\0"): bytes.fromhex(v).ljust(8, b"\0") for k, v in self.ANSWERS.items()}

    def __call__(self, request):
        return self.answers.get(bytes(request))
