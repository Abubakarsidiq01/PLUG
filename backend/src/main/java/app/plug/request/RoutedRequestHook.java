package app.plug.request;

import app.plug.request.RequestPayloads.Resource;

/// Called once a request is routed and still live, inside the worker's transaction and under the
/// request's lock. Restricted-intent screening has already passed: a refused ask is never created.
public interface RoutedRequestHook {
    void routed(Resource request);
}
