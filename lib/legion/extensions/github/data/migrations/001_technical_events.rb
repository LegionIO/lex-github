# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:github_technical_feeds) do
      primary_key :id
      String :tenant_id, size: 64, null: false
      String :repository, size: 112, null: false
      Integer :generation, null: false, default: 0
      String :checkpoint, text: true
      Integer :pending_task_id
      String :pending, text: true
      unique %i[tenant_id repository]
    end
  end
end
