%% Test helpers: count ETS tables, keep one value across a call, measure a
%% term as another process would receive it, count across processes, and
%% call a function in another process.
-module(decisions_test_ffi).
-export([
    table_count/0,
    stash/1,
    unstash/0,
    copied_bytes/1,
    new_counter/0,
    next/1,
    in_another_process/1,
    all_at_once/2,
    read_file/1
]).

%% A counter every process can bump.
new_counter() -> atomics:new(1, []).

next(Counter) -> atomics:add_get(Counter, 1, 1).

%% `Body()` run in a new process, waited for.
in_another_process(Body) ->
    Caller = self(),
    Tag = make_ref(),
    spawn(fun() -> Caller ! {Tag, Body()} end),
    receive
        {Tag, Value} -> Value
    after 5000 -> erlang:error(no_answer_from_the_other_process)
    end.

%% `Body()` run in `Count` processes released together, waited for; the
%% answers in the order they arrived.
all_at_once(Count, Body) ->
    Caller = self(),
    Tag = make_ref(),
    Go = make_ref(),
    Pids = [
        spawn(fun() ->
            receive
                Go -> Caller ! {Tag, Body()}
            end
        end)
     || _ <- lists:seq(1, Count)
    ],
    [Pid ! Go || Pid <- Pids],
    [
        receive
            {Tag, Value} -> Value
        after 5000 -> erlang:error(no_answer_from_the_other_processes)
        end
     || _ <- Pids
    ].

table_count() -> length(ets:all()).

stash(Value) ->
    put(decisions_test_stash, Value),
    nil.

unstash() -> get(decisions_test_stash).

%% The bytes a copy of the term takes when sent to another process: the
%% flat size, which does not keep sharing, times the word size.
copied_bytes(Term) -> erts_debug:flat_size(Term) * erlang:system_info(wordsize).

%% A file of text, as {ok, Binary} or {error, nil}.
read_file(Path) ->
    case file:read_file(Path) of
        {ok, Text} -> {ok, Text};
        {error, _} -> {error, nil}
    end.
