%% Test probes below Gleam: how much work and how many messages a process
%% has.
-module(probe_ffi).
-export([reductions/0, mailbox/0, suspend/1, resume/1, waiting_for_lock/1]).

%% The reductions the calling process has run so far.
reductions() ->
    {reductions, Count} = erlang:process_info(self(), reductions),
    Count.

%% How many messages wait in the calling process's mailbox.
mailbox() ->
    {message_queue_len, Length} = erlang:process_info(self(), message_queue_len),
    Length.

%% Hold a process still, and let it go again.
suspend(Pid) -> erlang:suspend_process(Pid), nil.
resume(Pid) -> erlang:resume_process(Pid), nil.

%% Whether the process is blocked waiting for a store lock: it is waiting,
%% and its stack is inside the store's lock acquisition (`take`).
waiting_for_lock(Pid) ->
    case erlang:process_info(Pid, [status, current_stacktrace]) of
        [{status, waiting}, {current_stacktrace, Stack}] ->
            lists:any(
                fun({Module, Function, _, _}) ->
                    Module =:= 'decisions_otp@store' andalso Function =:= take
                end,
                Stack
            );
        _ -> false
    end.
