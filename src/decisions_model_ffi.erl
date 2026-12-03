%% Collects the reads a model received while `decisions/model.run` runs it.
%% The cell is a public table so that reads made in other processes (an
%% agent's tools) are counted. It is deleted however the model ends, and a
%% read pushed after that is ignored.
%%
%% Cells nest when a model runs another model. The process keeps the cells
%% open around it, innermost first, so that a model which reports its own
%% reads can stop the cells around it counting what it merely asked for
%% (`suspend`) and hand them what it reports when it ends (`resume`). The
%% count of suspensions lives in the cell, so a read made in another
%% process meanwhile is not counted either.
-module(decisions_model_ffi).
-export([with_cell/1, push/2, suspend/0, resume/2]).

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
        case ets:lookup(Cell, suspended) of
            [{suspended, Count}] when Count > 0 -> ok;
            _ -> ets:insert(Cell, {erlang:unique_integer([monotonic]), Ref})
        end
    catch
        error:badarg -> ok
    end,
    nil.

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
    try
        ets:update_counter(Cell, suspended, By, {suspended, 0})
    catch
        error:badarg -> 0
    end.

describe(_Class, #{message := Message}) when is_binary(Message) ->
    Message;
%% A depth of 30 keeps the rendering of a large term (a response body, a
%% state map) small; `decisions/model` cuts the text to its byte bound.
describe(Class, Reason) ->
    unicode:characters_to_binary(io_lib:format("~p: ~P", [Class, Reason, 30])).
