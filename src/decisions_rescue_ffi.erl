%% Runs a function and turns a raise into {error, Reason}, for the
%% conformance check of a savepoint whose body raises.
-module(decisions_rescue_ffi).
-export([rescue/1, on_raise/2]).

%% Run Body; when it raises, run Cleanup and raise the same again.
on_raise(Body, Cleanup) ->
    try Body()
    catch Class:Reason:Stack ->
        _ = Cleanup(),
        erlang:raise(Class, Reason, Stack)
    end.

rescue(Body) ->
    try {ok, Body()}
    catch
        _:Reason -> {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.
