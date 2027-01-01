package app.plug.identity;

/// Ends everything an account still has running with other people. Called inside the deletion transaction,
/// after the account row is locked and before anything else of the account changes.
public interface LiveWork {
    void end(String userId);
}
