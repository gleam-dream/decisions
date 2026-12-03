%% Collects the reads a model received while `decisions/model.run` runs it.
%% The cell is a public table so that reads made in other processes (an
%% agent's tools) are counted. It is deleted however the model ends, and a
%% read pushed after that is ignored.
%%
%% Cells nest when a model runs another model. The process keeps the cells
%% open around it, innermost first, so that a model which reports its own
%% reads can stop the cells around it counting what it merely asked for
%% (`suspend`) and hand them what it reports when it ends (`resume`). The
%% suspensions live in the cell, so a read made in another process meanwhile
%% is not counted either. Each is kept under the process that suspended, and
%% one whose process is dead is ignored: an isolated child killed while a
%% reporting model runs in it never resumes, and the run around it counts
%% again once it is gone, with no release step to forget.
%%
%% A run's snapshot is a public table too, keyed by a read's name and
%% argument, so that a tool's process or an isolated child reading through
%% the run's sources receives the content the run received first. It is
%% deleted when the run ends, or with its owner, and a read after that falls
%% through to the sources.
-module(decisions_model_ffi).
-export([
    with_cell/1,
    push/2,
    suspend/0,
    resume/2,
    open_now/0,
    inside/2,
    with_snapshot/1,
    remembered/3,
    remember/4
]).

-define(OPEN, decisions_model_open_cells).

with_cell(Body) ->
    Cell = ets:new(decisions_model_reads, [ordered_set, public]),
    Around = open_cells(),
    put(?OPEN, [Cell | Around]),
    try
        Value = Body(Cell),
        {ok, {Value, reads(Cell)}}
    catch
        Class:Reason -> {error, {describe(Class, Reason), reads(Cell)}}
    after
        put(?OPEN, Around),
        ets:delete(Cell)
    end.

open_cells() ->
    case get(?OPEN) of
        undefined -> [];
        Cells -> Cells
    end.

%% The reads pushed so far, in the order they were pushed.
reads(Cell) ->
    [Ref || {Key, Ref} <- ets:tab2list(Cell), is_integer(Key)].

push(Cell, Ref) ->
    try
        case suspended(Cell) of
            true -> ok;
            false -> ets:insert(Cell, {erlang:unique_integer([monotonic]), Ref})
        end
    catch
        error:badarg -> ok
    end,
    nil.

%% Whether a live process holds a suspension of the cell.
suspended(Cell) ->
    Holders = ets:select(Cell, [
        {{{suspended, '$1'}, '$2'}, [{'>', '$2', 0}], ['$1']}
    ]),
    lists:any(fun erlang:is_process_alive/1, Holders).

%% Stop every cell open around the caller counting, and return them for
%% `resume`.
suspend() ->
    Cells = open_cells(),
    lists:foreach(fun(Cell) -> suspended(Cell, 1) end, Cells),
    Cells.

%% Let the cells count again, and give each the reads the model reported,
%% in order, at the place it ran.
resume(Cells, Reads) ->
    lists:foreach(fun(Cell) -> suspended(Cell, -1) end, Cells),
    lists:foreach(
        fun(Cell) -> lists:foreach(fun(Ref) -> push(Cell, Ref) end, Reads) end,
        Cells
    ),
    nil.

suspended(Cell, By) ->
    Key = {suspended, self()},
    try
        ets:update_counter(Cell, Key, By, {Key, 0})
    catch
        error:badarg -> 0
    end.

%% The cells open around the caller, carried to another process with
%% `inside`: a model run there counts its reads in them, and a reporting
%% model it runs suspends them, as if it ran in the caller.
open_now() -> open_cells().

inside(Cells, Body) ->
    Before = get(?OPEN),
    put(?OPEN, Cells),
    try
        Body()
    after
        case Before of
            undefined -> erase(?OPEN);
            _ -> put(?OPEN, Before)
        end
    end.

with_snapshot(Body) ->
    Snapshot = ets:new(decisions_model_snapshot, [set, public]),
    try
        Body(Snapshot)
    after
        ets:delete(Snapshot)
    end.

remembered(Snapshot, Name, Argument) ->
    try ets:lookup(Snapshot, {Name, Argument}) of
        [{_, Captured}] -> {ok, Captured};
        [] -> {error, nil}
    catch
        error:badarg -> {error, nil}
    end.

%% The first content remembered wins: of two reads that missed at once, the
%% later one receives what the earlier one remembered.
remember(Snapshot, Name, Argument, Captured) ->
    try
        case ets:insert_new(Snapshot, {{Name, Argument}, Captured}) of
            true -> Captured;
            false -> ets:lookup_element(Snapshot, {Name, Argument}, 2)
        end
    catch
        error:badarg -> Captured
    end.

describe(_Class, #{message := Message}) when is_binary(Message) ->
    Message;
%% A depth of 30 keeps the rendering of a large term (a response body, a
%% state map) small; `decisions/model` cuts the text to its byte bound.
describe(Class, Reason) ->
    unicode:characters_to_binary(io_lib:format("~p: ~P", [Class, Reason, 30])).
