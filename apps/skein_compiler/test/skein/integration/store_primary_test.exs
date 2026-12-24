defmodule Skein.Integration.StorePrimaryTest do
  # Not async: all modules share one store
  use ExUnit.Case, async: false

  @moduledoc """
  A table is keyed by the `@primary` field of its record type, whatever its name is
  (spec §3.2 and §6.2). Here it is `sku`, not `id`.
  """

  setup do
    Skein.Runtime.Store.clear("items")
    :ok
  end

  test "a sku-primary table round-trips put -> get -> delete" do
    {:module, mod} =
      Skein.Compiler.compile_string("""
      module Inventory {
        capability store.table("items", Item)

        type Item { sku: String @primary, qty: Int }

        fn restock(sku: String, qty: Int) -> Result[Item, StoreError] {
          store.items.put(Item { sku: sku, qty: qty })
        }

        fn lookup_qty(sku: String) -> Int {
          match store.items.get(sku) {
            Ok(item)  -> item.qty
            Err(_)    -> 0
          }
        }

        fn remove(sku: String) -> Result[String, StoreError] {
          store.items.delete(sku)
        }
      }
      """)

    assert {:ok, %{sku: "SKU-9", qty: 4}} = mod.restock("SKU-9", 4)
    assert mod.lookup_qty("SKU-9") == 4
    assert {:ok, "SKU-9"} = mod.remove("SKU-9")
    assert mod.lookup_qty("SKU-9") == 0
  end

  test "an id-primary table keeps working identically" do
    {:module, mod} =
      Skein.Compiler.compile_string("""
      module Users {
        capability store.table("items", User)

        type User { id: String @primary, name: String }

        fn save(id: String, name: String) -> Result[User, StoreError] {
          store.items.put(User { id: id, name: name })
        }

        fn find(id: String) -> Result[User, StoreError] {
          store.items.get(id)
        }
      }
      """)

    assert {:ok, %{id: "u1", name: "Ada"}} = mod.save("u1", "Ada")
    assert {:ok, %{id: "u1", name: "Ada"}} = mod.find("u1")
  end
end
