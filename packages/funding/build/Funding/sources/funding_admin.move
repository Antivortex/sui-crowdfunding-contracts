module funding_addr::funding_admin {

    use funding_addr::funding_roles::{Self, RolesState};

    const BASIS_POINTS_MAX: u64 = 10000;

    #[error] const E_NOT_ADMIN_OR_OWNER: u64 = 304;
    #[error] const E_NOT_OWNER: u64 = 305;
    #[error] const E_FEE_TOO_HIGH: u64 = 315;
    #[error] const E_BET_TOO_SMALL: u64 = 319;
    #[error] const E_BET_TOO_LARGE: u64 = 320;
    
    const DEFAULT_CONTENT_EVAL_BETTING_TIMEFRAME_MS: u64 = 1 * 24 * 60 * 60 * 1000;
    const DEFAULT_CONTENT_EVAL_DISPUTE_TIMEFRAME_MS: u64 = 1 * 24 * 60 * 60 * 1000;
    const DEFAULT_MIN_EVALUATION_BET: u64 = 1_000_000;
    const DEFAULT_MAX_EVALUATION_BET: u64 = 100_000_000;
    const DEFAULT_MAX_FUNDING_TYPE: u8 = 2;
    const DEFAULT_MAX_PARTICIPANT_ROLE: u8 = 3;

    /// Capability object granting admin access to this module's RolesState and settings.
    public struct FundingAdminCap has key, store {
        id: UID
    }

    /// Shared object holding admin-configurable settings and module roles.
    public struct FundingAdminState has key, store {
        id: UID,
        roles: RolesState,
        content_evaluation_betting_timeframe_ms: u64,
        content_evaluation_dispute_timeframe_ms: u64,
        min_evaluation_bet: u64,
        max_evaluation_bet: u64,
        protocol_fee_bps: u64,
        max_funding_type: u8,
        max_participant_role: u8
    }

    // --- Init ---
    fun init(ctx: &mut TxContext) {
        let sender = ctx.sender();

        let mut module_roles = funding_roles::create_roles_state(ctx);
        funding_roles::add_role_member(&mut module_roles, sender, funding_roles::admin_role(), ctx);
        funding_roles::add_role_member(&mut module_roles, sender, funding_roles::funding_creator_role(), ctx);
        funding_roles::add_role_member(&mut module_roles, sender, funding_roles::content_evaluator_role(), ctx);

        let admin_cap = FundingAdminCap {
            id: object::new(ctx)
        };

        let state = FundingAdminState {
            id: object::new(ctx),
            roles: module_roles,
            content_evaluation_betting_timeframe_ms: DEFAULT_CONTENT_EVAL_BETTING_TIMEFRAME_MS,
            content_evaluation_dispute_timeframe_ms: DEFAULT_CONTENT_EVAL_DISPUTE_TIMEFRAME_MS,
            min_evaluation_bet: DEFAULT_MIN_EVALUATION_BET,
            max_evaluation_bet: DEFAULT_MAX_EVALUATION_BET,
            protocol_fee_bps: 100,
            max_funding_type: DEFAULT_MAX_FUNDING_TYPE,
            max_participant_role: DEFAULT_MAX_PARTICIPANT_ROLE
        };

        transfer::public_transfer(admin_cap, sender);
        transfer::share_object(state);
    }

    // --- Admin Functions ---

    /// Set the timeframe for content evaluation betting.
    public entry fun set_content_evaluation_betting_timeframe(
        admin_state: &mut FundingAdminState,
        _cap: &FundingAdminCap,
        timeframe_ms: u64,
        ctx: &TxContext
    ) {
        assert_is_admin_or_owner(admin_state, ctx);
        admin_state.content_evaluation_betting_timeframe_ms = timeframe_ms;
    }

    /// Set the timeframe for content evaluation dispute voting.
    public entry fun set_content_evaluation_dispute_timeframe(
        admin_state: &mut FundingAdminState,
        _cap: &FundingAdminCap,
        timeframe_ms: u64,
        ctx: &TxContext
    ) {
        assert_is_admin_or_owner(admin_state, ctx);
        admin_state.content_evaluation_dispute_timeframe_ms = timeframe_ms;
    }

    /// Set the minimum evaluation bet amount.
    public entry fun set_min_evaluation_bet(
        admin_state: &mut FundingAdminState,
        _cap: &FundingAdminCap,
        amount: u64,
        ctx: &TxContext
    ) {
        assert_is_admin_or_owner(admin_state, ctx);
        assert!(amount <= admin_state.max_evaluation_bet, E_BET_TOO_SMALL);
        admin_state.min_evaluation_bet = amount;
    }

    /// Set the maximum evaluation bet amount.
    public entry fun set_max_evaluation_bet(
        admin_state: &mut FundingAdminState,
        _cap: &FundingAdminCap,
        amount: u64,
        ctx: &TxContext
    ) {
        assert_is_admin_or_owner(admin_state, ctx);
        assert!(amount >= admin_state.min_evaluation_bet, E_BET_TOO_LARGE);
        admin_state.max_evaluation_bet = amount;
    }

    /// Set the protocol fee (in basis points).
    public entry fun set_protocol_fee(
        admin_state: &mut FundingAdminState,
        _cap: &FundingAdminCap,
        fee_bps: u64,
        ctx: &mut TxContext
    ) {
        assert_is_owner(&admin_state.roles, ctx.sender(), E_NOT_OWNER);
        assert!(fee_bps <= BASIS_POINTS_MAX, E_FEE_TOO_HIGH);
        admin_state.protocol_fee_bps = fee_bps;
    }

    /// Set the maximum funding type identifier.
    public entry fun set_max_funding_type(
        admin_state: &mut FundingAdminState,
        _cap: &FundingAdminCap,
        new_max_type: u8,
        ctx: &TxContext
    ) {
        assert_is_admin_or_owner(admin_state, ctx);
        admin_state.max_funding_type = new_max_type;
    }

    // --- Utility Functions ---

    fun assert_is_admin_or_owner(admin_state: &FundingAdminState, ctx: &TxContext) {
        let sender = ctx.sender();
        assert!(funding_roles::is_admin(&admin_state.roles, sender) || funding_roles::is_owner(&admin_state.roles, sender), E_NOT_ADMIN_OR_OWNER);
    }

    fun assert_is_owner(roles_state: &funding_roles::RolesState, sender: address, error_code: u64) {
        assert!(funding_roles::is_owner(roles_state, sender), error_code);
    }

    // --- Accessors ---

    public fun get_roles(admin_state: &FundingAdminState): &RolesState {
        &admin_state.roles
    }

    public fun get_betting_timeframe(admin_state: &FundingAdminState): u64 {
        admin_state.content_evaluation_betting_timeframe_ms
    }

    public fun get_dispute_timeframe(admin_state: &FundingAdminState): u64 {
        admin_state.content_evaluation_dispute_timeframe_ms
    }

    public fun get_min_bet(admin_state: &FundingAdminState): u64 {
        admin_state.min_evaluation_bet
    }

    public fun get_max_bet(admin_state: &FundingAdminState): u64 {
        admin_state.max_evaluation_bet
    }

    public fun get_protocol_fee_bps(admin_state: &FundingAdminState): u64 {
        admin_state.protocol_fee_bps
    }

    public fun get_max_funding_type(admin_state: &FundingAdminState): u8 {
        admin_state.max_funding_type 
    }

    public fun get_max_participant_role(admin_state: &FundingAdminState): u8 {
        admin_state.max_participant_role
    }
}