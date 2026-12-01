// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/**
 * @title IOperationsAdmin
 * @author BitChill team: Antonio Rodríguez-Ynyesto
 * @notice Governance registry for route classes, token handlers, swappers, and per-pair deposit pause.
 * @dev The owner registers route classes and token-route handlers once, preserving exits through
 *      retired routes. One handler address may back only one pair because its accounting is keyed by
 *      user alone. All registry mutations are owner-only. Deposit pauses block only schedule creation
 *      and deposits, not interest top-ups. The swapper allowlist remains mutable.
 */
interface IOperationsAdmin {
    /**
     * @notice Classification recorded when a route index is registered.
     * @dev `Unregistered` is the mapping default. Once an index is `Idle` or `Lending`, it is never mutated.
     */
    enum RouteClass {
        Unregistered,
        Idle,
        Lending
    }

    /**
     * @notice The per-`(token, routeIndex)` pair state: who holds the funds, and whether new
     *         deposits are accepted.
     * @dev One slot (21 of 32 bytes). An unassigned pair reads as `(address(0), false)`.
     */
    struct TokenRoute {
        address handler;
        bool depositsPaused;
    }

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/
    /// @notice A handler was assigned to a `(token, routeIndex)` pair. Add-only.
    event OperationsAdmin__HandlerAssigned(address indexed token, uint256 routeIndex, address indexed handler);
    /// @notice A route index was classified as idle (`lends == false`) or lending. One-shot.
    event OperationsAdmin__RouteRegistered(uint256 index, bool lends);
    /// @notice `swapper` was added to the allowlist. Every emit is a real transition.
    event OperationsAdmin__SwapperAdded(address indexed swapper);
    /// @notice `swapper` was removed from the allowlist. Every emit is a real transition.
    event OperationsAdmin__SwapperRevoked(address indexed swapper);
    /// @notice New deposits for this pair were paused or unpaused. Every emit is a real transition.
    event OperationsAdmin__DepositsPauseSet(address indexed token, uint256 routeIndex, bool paused);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/
    /// @notice A handler must be a contract, not an EOA.
    error OperationsAdmin__EoaCannotBeHandler(address newHandler);
    /// @notice `handler` does not ERC-165 advertise `ITokenHandler`.
    error OperationsAdmin__ContractIsNotTokenHandler(address newHandler);
    /// @notice A lending route requires ERC-165 `ILendingHandler`.
    error OperationsAdmin__ContractIsNotLendingHandler(address handler);
    /// @notice An idle route rejects a handler that advertises `ILendingHandler`.
    error OperationsAdmin__LendingHandlerOnIdleRoute(address handler);
    /// @notice `handler` holds a different stablecoin than the `token` it is being assigned for.
    error OperationsAdmin__HandlerTokenMismatch(address token, address handler);
    /// @notice `handler` answers to a DcaManager that is not pinned to this registry.
    error OperationsAdmin__HandlerDcaManagerMismatch(address handler, address dcaManager);
    /// @notice This route index is already classified and cannot be changed.
    error OperationsAdmin__RouteAlreadyRegistered(uint256 index);
    /// @notice Handler assignment requires a registered route index.
    error OperationsAdmin__RouteNotRegistered(uint256 index);
    /// @notice This `(token, routeIndex)` already has a handler.
    error OperationsAdmin__HandlerAlreadyAssigned(address token, uint256 routeIndex);
    /// @notice This handler address already backs another pair.
    error OperationsAdmin__HandlerAddressAlreadyInUse(address handler);
    /// @notice Deposit pause requires a pair that already has a handler.
    error OperationsAdmin__HandlerNotAssigned(address token, uint256 routeIndex);
    /// @notice `setDepositsPaused` must change the flag; a repeated write reverts.
    error OperationsAdmin__DepositsPauseUnchanged(address token, uint256 routeIndex, bool paused);
    /// @notice `addSwapper` must add a new swapper and `revokeSwapper` must remove a current one.
    error OperationsAdmin__SwapperUnchanged(address swapper, bool allowed);
    /// @notice `addSwapper` rejects `address(0)`.
    error OperationsAdmin__SwapperIsZeroAddress();

    /*//////////////////////////////////////////////////////////////
                           EXTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Register a route index as idle or lending. One-shot: the class is never changed or deleted.
     * @param index The route index to register. Must fit `uint32`, the width the packed schedule
     *        stores. Index 0 is pre-registered as idle by the constructor, which emits
     *        `RouteRegistered(0, false)` like any other registration.
     * @param lends True to classify the route as lending; false to classify it as idle.
     * @dev Recovery from a mistaken class is a new index, not a mutation of this one.
     */
    function registerRoute(uint256 index, bool lends) external;

    /**
     * @notice Assign the token handler for a `(token, routeIndex)` pair. Add-only: reassignment reverts.
     * @param token The stablecoin whose handler is being assigned.
     * @param routeIndex The registered route index (idle or lending). Must fit `uint32`.
     * @param handler The TokenHandler for that token and route, not yet assigned anywhere in this admin.
     * @dev Requires ERC-165 `ITokenHandler`; lending routes also require `ILendingHandler`, while idle
     *      routes reject it. The handler's `i_stablecoin()` must be `token`, and its
     *      reported manager must return this registry from `i_operationsAdmin()`. This proves registry
     *      affiliation, not canonical manager identity. Before assignment, the owner must verify the
     *      handler's immutable `i_dcaManager()` equals the intended deployment's manager and its code
     *      matches the released artifact. One handler address may back only one pair.
     *      An accepted handler bound to another manager permanently occupies the pair and rejects deposits
     *      through the intended manager. Recovery from a mistaken assignment uses a new route because
     *      this registry cannot prove a handler is empty.
     */
    function assignHandler(address token, uint256 routeIndex, address handler) external;

    /**
     * @notice Pause or unpause new stablecoin deposits for one assigned `(token, routeIndex)` pair.
     * @param token The stablecoin whose deposits are being paused.
     * @param routeIndex The route index whose deposits are being paused. Must fit `uint32`.
     * @param paused True to block new deposits, false to allow them again.
     * @dev A circuit breaker for one `(token, routeIndex)` pair, not a protocol pause. Checked only
     *      before schedule creation and deposit move cash; every other pair is untouched. The pause
     *      does not block purchases, edits, deletion or withdrawals. A protected window can block
     *      edits, deletion and withdrawals. The route's external venues can block purchases and exits:
     *      its swap venue or, on a lending route, its lending venue. The pair must be assigned and
     *      the flag must change; each pair is updated separately.
     */
    function setDepositsPaused(address token, uint256 routeIndex, bool paused) external;

    /**
     * @notice Add `swapper` to the swapper allowlist. Does not replace other swappers.
     * @param swapper The swapper address. Must not be `address(0)` or already a swapper.
     */
    function addSwapper(address swapper) external;

    /**
     * @notice Remove `swapper` from the swapper allowlist.
     * @param swapper The swapper address. Must be a current swapper.
     */
    function revokeSwapper(address swapper) external;

    /*//////////////////////////////////////////////////////////////
                                GETTERS
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Whether `account` is an authorized swapper.
     * @param account Address to query.
     * @return True if `account` is on the swapper allowlist.
     */
    function isSwapper(address account) external view returns (bool);

    /**
     * @notice Recorded class of `index`.
     * @param index The route index. Must fit `uint32`.
     * @return The registered class, or `Unregistered` if it has never been classified.
     */
    function getRouteClass(uint256 index) external view returns (RouteClass);

    /**
     * @notice Handler registered for a token and route index.
     * @param token The stablecoin.
     * @param routeIndex The route index. Must fit `uint32`.
     * @return handler The TokenHandler, or `address(0)` if none is assigned.
     */
    function getHandler(address token, uint256 routeIndex) external view returns (address handler);

    /**
     * @notice Whether new deposits to `(token, routeIndex)` are currently blocked.
     * @param token The stablecoin.
     * @param routeIndex The route index. Must fit `uint32`.
     * @return paused True when `DcaManager` must reject new deposits for this pair.
     * @dev False for unassigned pairs: only an assigned pair can be paused.
     */
    function areDepositsPaused(address token, uint256 routeIndex) external view returns (bool paused);
}
