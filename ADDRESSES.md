# Addresses

## BitChill contracts

### V2 (Rootstock mainnet)

`DeployFinal` deployed these contracts on 2026-12-26. All eight have a full-match verification on
Blockscout. The Safe owns all eight. At launch, the app and the keeper use only DOC.

- Deployment ID: `rsk-mainnet-v2`
- Release: tag `v2.0.0`, commit `f2e3882fbbf49d97bff8d5ebb63932816c81dbe2`
- Chain ID: 30
- Deployment block: 9529462 (`OperationsAdmin` creation)

| Contract | Address |
|---|---|
| `OperationsAdmin` | [`0xC5DDbC3Ad1d7F4bfb86464d9041437Eb24CbbCeA`](https://rootstock.blockscout.com/address/0xC5DDbC3Ad1d7F4bfb86464d9041437Eb24CbbCeA) |
| `DcaManager` | [`0xDCA2e2c8545D0f6943597339a7631272C3F45886`](https://rootstock.blockscout.com/address/0xDCA2e2c8545D0f6943597339a7631272C3F45886) |
| DOC idle (`IdleDocHandlerMoc`) | [`0xA7d938CAa23e95f1f21d36E6020C043D50a88F3B`](https://rootstock.blockscout.com/address/0xA7d938CAa23e95f1f21d36E6020C043D50a88F3B) |
| DOC LayerBank (`LayerBankDocHandlerMoc`) | [`0x9FC9067Dd1fE1ea6c6C821168cA74e908DB21025`](https://rootstock.blockscout.com/address/0x9FC9067Dd1fE1ea6c6C821168cA74e908DB21025) |
| USDRIF idle (`IdleHandlerDex`) | [`0x931218e5c55Ea74b3641c635cE23124de930f8cD`](https://rootstock.blockscout.com/address/0x931218e5c55Ea74b3641c635cE23124de930f8cD) |
| USDRIF LayerBank (`LayerBankHandlerDex`) | [`0x7734bC3Bd1B231F53a59A664e14c0621C43Da4a3`](https://rootstock.blockscout.com/address/0x7734bC3Bd1B231F53a59A664e14c0621C43Da4a3) |
| USDT0 idle (`IdleHandlerDex`) | [`0x820d123e90d8F2DF80F6587721AD753952Fd941a`](https://rootstock.blockscout.com/address/0x820d123e90d8F2DF80F6587721AD753952Fd941a) |
| USDT0 LayerBank (`LayerBankHandlerDex`) | [`0x22C88E7d8d503A2F40C6Af29175e5587690F47e9`](https://rootstock.blockscout.com/address/0x22C88E7d8d503A2F40C6Af29175e5587690F47e9) |

Roles:

| Role | Rootstock mainnet | Source |
|---|---|---|
| Owner (BitChill Safe, 2-of-3) | `0xdeAbdc410aB7B0f1Da830A6b355B5b938208315f` | `MAINNET_OWNER` |
| Fee collector | `0x4f62b4De416da22f50da3Ad2d2f3a08746A4513B` | `MAINNET_FEE_COLLECTOR` |
| Keeper (initial swapper) | `0x12a4D6aBe86Ba2aa12384A40Cf65cf3c3c7D1464` | `INITIAL_SWAPPER` |
| Deployer (no owner role after handoff) | `0xD933a9E633dC5741AfC0e7aA0F3E8123c27486B8` | Broadcast `--sender` |

## External contracts the deployment binds to (Rootstock mainnet)

Taken from `script/DeployFinal.s.sol` and `script/Constants.sol`, which are the source of truth. The
last column says how each address reaches a handler. Addresses passed to a constructor are immutable
there, except the MoC oracle, which a Dex handler's owner can replace with `setMocOracle`. Swap paths
are an owner-managed allowlist: the owner can allow or revoke paths through other tokens and pools
with `setPurchasePathAllowed`.

| Contract | Address | How it is bound |
|---|---|---|
| DOC | `0xe700691dA7b9851F2F35f8b8182c69c53CcaD9Db` | Constructor of the DOC handlers |
| USDRIF | `0x3A15461d8aE0F0Fb5Fa2629e9DA7D66A794a6e37` | Constructor of the USDRIF handlers |
| USDT0 (6 decimals) | `0x779Ded0c9e1022225f8E0630b35a9b54bE713736` | Constructor of the USDT0 handlers. Also the intermediate token of the USDRIF handlers' initial path, which their constructor allowlists |
| WRBTC | `0x542fDA317318eBF1d3DEAf76E0b632741A7e677d` | Constructor of the Dex handlers |
| Money on Chain proxy | `0xf773B590aF754D597770937Fa8ea7AbDf2668370` | Constructor of the DOC handlers (`redeemFreeDoc`) |
| Money on Chain BTC/USD oracle | `0xe2927A0620b82A66D67F678FC9b826B0E01B1bFD` | Constructor of the Dex handlers (swap floor); replaceable |
| Uniswap V3 SwapRouter02 | `0x0B14ff67f0014046b4b99057Aec4509640b3947A` | Constructor of the Dex handlers |
| LayerBank aToken, DOC (lRooDOC) | `0x3F04280C66314b78E9712A41BF8C1A214460cAa2` | Constructor of `LayerBankDocHandlerMoc` |
| LayerBank aToken, USDRIF (lRooUSDRIF) | `0xc96fBD12bE56Dd565b258d243344bCf792A51128` | Constructor of `LayerBankHandlerDex` (USDRIF) |
| LayerBank aToken, USDT0 (lRooUSDT0) | `0x6bE7d4cfCe825b106aa88F6916A412c5af230Ec0` | Constructor of `LayerBankHandlerDex` (USDT0) |
| LayerBank Pool | `0x526D06c65777eA6D56d7a1Dd47cD79230dDf72E9` | Not passed in. Each LayerBank handler reads it from its aToken's `POOL()` at construction and stores it as an immutable |

The alternate USDRIF path through legacy USDT is excluded from the initial deployment. Sovryn is a
legacy adapter that is never deployed. Their historical integration details remain in the original
audit reports and the legacy adapter's test configuration.

Explorer: <https://rootstock.blockscout.com>.

`DeployFinal` does not run on Rootstock testnet, which has no LayerBank aTokens or Uniswap V3
deployment for this map. Testnet and local addresses used by the test lanes are in
`script/MocHelperConfig.s.sol`, `script/DexHelperConfig.s.sol`, and `script/UsdrifHelperConfig.s.sol`.
