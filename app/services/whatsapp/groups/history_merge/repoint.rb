# Points rows of any table from one record to another, in bulk, for Whatsapp::Groups::HistoryMerge:
# from a dropped copy of a message to the copy kept, from an old conversation to the group's. Which
# tables hold such a column is read from the database, so a table added later (by a fork, by the Pro
# edition, by a future release) is not left pointing at a row that is about to be deleted.
#
# A table with a unique index over the column may already hold the equivalent row for the target (an
# agent who took part in both conversations, the same SLA applied to both). Such a table is named
# with `on_conflict: :drop`, and the old row goes, since the target already has it. Any other
# conflict is raised: the merge stops rather than delete something nobody decided about.
module Whatsapp::Groups::HistoryMerge::Repoint
  SLICE = 1000

  module_function

  # The tables, other than `except`, with an integer column of that name. Read once per process: a
  # run asks for every group, and the schema does not change under it.
  def tables_with(column, except: [])
    @tables_with ||= {}
    all = @tables_with[column] ||= connection.tables.sort.select do |table|
      connection.columns(table).any? { |col| col.name == column && col.type == :integer }
    end
    all - except
  end

  # `mapping` is { old id => new id }. `scope` is extra SQL for the rows to touch (a polymorphic type).
  def remap(table, column, mapping, on_conflict: :raise, scope: nil)
    mapping.each_slice(SLICE) do |slice|
      values = slice.map { |from, to| "(#{Integer(from)}, #{Integer(to)})" }.join(', ')
      where = "t.#{column} = m.old_id#{" AND #{scope}" if scope}"
      sql = "UPDATE #{table} AS t SET #{column} = m.new_id FROM (VALUES #{values}) AS m(old_id, new_id) WHERE #{where}"
      connection.transaction(requires_new: true) { connection.exec_update(sql) }
    rescue ActiveRecord::RecordNotUnique
      remap_one_by_one(table, column, slice.to_h, on_conflict, scope)
    end
  end

  def remap_one_by_one(table, column, mapping, on_conflict, scope)
    ids = connection.select_rows("SELECT id, #{column} FROM #{table} WHERE #{column} IN (#{mapping.keys.map { |id| Integer(id) }.join(', ')})" \
                                 "#{" AND #{scope}" if scope}")
    ids.each do |id, from|
      connection.transaction(requires_new: true) do
        connection.exec_update("UPDATE #{table} SET #{column} = #{Integer(mapping.fetch(from.to_i))} WHERE id = #{Integer(id)}")
      end
    rescue ActiveRecord::RecordNotUnique
      raise unless on_conflict == :drop

      connection.exec_delete("DELETE FROM #{table} WHERE id = #{Integer(id)}")
    end
  end

  def count(table, column, ids, scope: nil)
    return 0 if ids.empty?

    connection.select_value("SELECT COUNT(*) FROM #{table} WHERE #{column} IN (#{ids.map { |id| Integer(id) }.join(', ')})" \
                            "#{" AND #{scope}" if scope}").to_i
  end

  def connection = ActiveRecord::Base.connection
end
