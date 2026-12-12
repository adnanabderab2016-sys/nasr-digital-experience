export type Json =
  | string
  | number
  | boolean
  | null
  | { [key: string]: Json | undefined }
  | Json[]

export type Database = {
  // Allows to automatically instantiate createClient with right options
  // instead of createClient<Database, { PostgrestVersion: 'XX' }>(URL, KEY)
  __InternalSupabase: {
    PostgrestVersion: "17.1"
  }
  public: {
    Tables: {
      admin_settings: {
        Row: {
          category: string
          created_at: string
          id: string
          key: string
          organization_id: string | null
          updated_at: string
          value: Json | null
        }
        ComputedFields: never
        Insert: {
          category?: string
          created_at?: string
          id?: string
          key: string
          organization_id?: string | null
          updated_at?: string
          value?: Json | null
        }
        Update: {
          category?: string
          created_at?: string
          id?: string
          key?: string
          organization_id?: string | null
          updated_at?: string
          value?: Json | null
        }
        Relationships: [
          {
            foreignKeyName: "admin_settings_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      ai_alerts: {
        Row: {
          alert_type: string
          body: string | null
          created_at: string
          entity_id: string | null
          entity_type: string | null
          id: string
          is_resolved: boolean
          organization_id: string | null
          severity: string
          title: string
        }
        ComputedFields: never
        Insert: {
          alert_type: string
          body?: string | null
          created_at?: string
          entity_id?: string | null
          entity_type?: string | null
          id?: string
          is_resolved?: boolean
          organization_id?: string | null
          severity?: string
          title: string
        }
        Update: {
          alert_type?: string
          body?: string | null
          created_at?: string
          entity_id?: string | null
          entity_type?: string | null
          id?: string
          is_resolved?: boolean
          organization_id?: string | null
          severity?: string
          title?: string
        }
        Relationships: [
          {
            foreignKeyName: "ai_alerts_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      ai_recommendation_cards: {
        Row: {
          calculation: NonNullable<Json>
          confidence_score: number | null
          created_at: string
          created_by: string | null
          expected_impact: NonNullable<Json>
          explanation: string
          id: string
          organization_id: string
          recommendation_type: string
          snapshot_id: string | null
          source_metrics: NonNullable<Json>
          status: string
          suggested_action: string | null
          suggested_action_payload: NonNullable<Json>
          title: string
          updated_at: string
          why: string
        }
        ComputedFields: never
        Insert: {
          calculation?: NonNullable<Json>
          confidence_score?: number | null
          created_at?: string
          created_by?: string | null
          expected_impact?: NonNullable<Json>
          explanation: string
          id?: string
          organization_id: string
          recommendation_type: string
          snapshot_id?: string | null
          source_metrics?: NonNullable<Json>
          status?: string
          suggested_action?: string | null
          suggested_action_payload?: NonNullable<Json>
          title: string
          updated_at?: string
          why: string
        }
        Update: {
          calculation?: NonNullable<Json>
          confidence_score?: number | null
          created_at?: string
          created_by?: string | null
          expected_impact?: NonNullable<Json>
          explanation?: string
          id?: string
          organization_id?: string
          recommendation_type?: string
          snapshot_id?: string | null
          source_metrics?: NonNullable<Json>
          status?: string
          suggested_action?: string | null
          suggested_action_payload?: NonNullable<Json>
          title?: string
          updated_at?: string
          why?: string
        }
        Relationships: [
          {
            foreignKeyName: "ai_recommendation_cards_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "ai_recommendation_cards_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "ai_recommendation_cards_snapshot_id_fkey"
            columns: ["snapshot_id"]
            isOneToOne: false
            referencedRelation: "onyx_snapshots"
            referencedColumns: ["id"]
          },
        ]
      }
      ai_tasks: {
        Row: {
          assigned_to: string | null
          completed_at: string | null
          created_at: string
          description: string | null
          id: string
          organization_id: string | null
          priority: string
          status: string
          task_type: string | null
          title: string
        }
        ComputedFields: never
        Insert: {
          assigned_to?: string | null
          completed_at?: string | null
          created_at?: string
          description?: string | null
          id?: string
          organization_id?: string | null
          priority?: string
          status?: string
          task_type?: string | null
          title: string
        }
        Update: {
          assigned_to?: string | null
          completed_at?: string | null
          created_at?: string
          description?: string | null
          id?: string
          organization_id?: string | null
          priority?: string
          status?: string
          task_type?: string | null
          title?: string
        }
        Relationships: [
          {
            foreignKeyName: "ai_tasks_assigned_to_fkey"
            columns: ["assigned_to"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "ai_tasks_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      ai_usage_budgets: {
        Row: {
          ai_enabled: boolean
          daily_cost_limit: number
          daily_token_limit: number
          fallback_enabled: boolean
          id: string
          monthly_cost_limit: number
          monthly_token_limit: number
          organization_id: string
          per_request_cost_limit: number
          updated_at: string
          updated_by: string | null
        }
        ComputedFields: never
        Insert: {
          ai_enabled?: boolean
          daily_cost_limit?: number
          daily_token_limit?: number
          fallback_enabled?: boolean
          id?: string
          monthly_cost_limit?: number
          monthly_token_limit?: number
          organization_id: string
          per_request_cost_limit?: number
          updated_at?: string
          updated_by?: string | null
        }
        Update: {
          ai_enabled?: boolean
          daily_cost_limit?: number
          daily_token_limit?: number
          fallback_enabled?: boolean
          id?: string
          monthly_cost_limit?: number
          monthly_token_limit?: number
          organization_id?: string
          per_request_cost_limit?: number
          updated_at?: string
          updated_by?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "ai_usage_budgets_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: true
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "ai_usage_budgets_updated_by_fkey"
            columns: ["updated_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      ai_usage_ledger: {
        Row: {
          created_at: string
          estimated_cost: number
          execution_time_ms: number
          fallback_used: boolean
          id: string
          input_tokens: number
          model_name: string
          organization_id: string
          output_tokens: number
          request_id: string
          result_status: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          estimated_cost?: number
          execution_time_ms?: number
          fallback_used?: boolean
          id?: string
          input_tokens?: number
          model_name: string
          organization_id: string
          output_tokens?: number
          request_id: string
          result_status?: string
        }
        Update: {
          created_at?: string
          estimated_cost?: number
          execution_time_ms?: number
          fallback_used?: boolean
          id?: string
          input_tokens?: number
          model_name?: string
          organization_id?: string
          output_tokens?: number
          request_id?: string
          result_status?: string
        }
        Relationships: [
          {
            foreignKeyName: "ai_usage_ledger_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      audit_logs: {
        Row: {
          action: string
          actor_id: string | null
          created_at: string
          entity_id: string | null
          entity_type: string | null
          id: string
          ip_address: string | null
          new_value: Json | null
          old_value: Json | null
          organization_id: string | null
        }
        ComputedFields: never
        Insert: {
          action: string
          actor_id?: string | null
          created_at?: string
          entity_id?: string | null
          entity_type?: string | null
          id?: string
          ip_address?: string | null
          new_value?: Json | null
          old_value?: Json | null
          organization_id?: string | null
        }
        Update: {
          action?: string
          actor_id?: string | null
          created_at?: string
          entity_id?: string | null
          entity_type?: string | null
          id?: string
          ip_address?: string | null
          new_value?: Json | null
          old_value?: Json | null
          organization_id?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "audit_logs_actor_id_fkey"
            columns: ["actor_id"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "audit_logs_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      background_job_attempts: {
        Row: {
          attempt_number: number
          completed_at: string | null
          duration_ms: number | null
          error_class: string | null
          error_detail: Json | null
          id: string
          input_units: number
          job_id: string
          memory_peak_mb: number | null
          organization_id: string
          output_units: number
          stage: string | null
          started_at: string
          status: string
        }
        ComputedFields: never
        Insert: {
          attempt_number: number
          completed_at?: string | null
          duration_ms?: number | null
          error_class?: string | null
          error_detail?: Json | null
          id?: string
          input_units?: number
          job_id: string
          memory_peak_mb?: number | null
          organization_id: string
          output_units?: number
          stage?: string | null
          started_at?: string
          status: string
        }
        Update: {
          attempt_number?: number
          completed_at?: string | null
          duration_ms?: number | null
          error_class?: string | null
          error_detail?: Json | null
          id?: string
          input_units?: number
          job_id?: string
          memory_peak_mb?: number | null
          organization_id?: string
          output_units?: number
          stage?: string | null
          started_at?: string
          status?: string
        }
        Relationships: [
          {
            foreignKeyName: "background_job_attempts_job_id_fkey"
            columns: ["job_id"]
            isOneToOne: false
            referencedRelation: "background_jobs"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "background_job_attempts_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      background_jobs: {
        Row: {
          attempt_count: number
          cancel_requested: boolean
          completed_at: string | null
          created_at: string
          created_by: string | null
          current_stage: string | null
          estimated_seconds_remaining: number | null
          failed_units: number
          id: string
          job_type: string
          last_error: Json | null
          locked_at: string | null
          locked_by: string | null
          max_attempts: number
          memory_budget_mb: number
          organization_id: string
          pause_requested: boolean
          payload: NonNullable<Json>
          processed_units: number
          progress_percent: number
          queue_name: string
          scheduled_at: string
          started_at: string | null
          status: string
          timeout_seconds: number
          total_units: number
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          attempt_count?: number
          cancel_requested?: boolean
          completed_at?: string | null
          created_at?: string
          created_by?: string | null
          current_stage?: string | null
          estimated_seconds_remaining?: number | null
          failed_units?: number
          id?: string
          job_type: string
          last_error?: Json | null
          locked_at?: string | null
          locked_by?: string | null
          max_attempts?: number
          memory_budget_mb?: number
          organization_id: string
          pause_requested?: boolean
          payload?: NonNullable<Json>
          processed_units?: number
          progress_percent?: number
          queue_name: string
          scheduled_at?: string
          started_at?: string | null
          status?: string
          timeout_seconds?: number
          total_units?: number
          updated_at?: string
        }
        Update: {
          attempt_count?: number
          cancel_requested?: boolean
          completed_at?: string | null
          created_at?: string
          created_by?: string | null
          current_stage?: string | null
          estimated_seconds_remaining?: number | null
          failed_units?: number
          id?: string
          job_type?: string
          last_error?: Json | null
          locked_at?: string | null
          locked_by?: string | null
          max_attempts?: number
          memory_budget_mb?: number
          organization_id?: string
          pause_requested?: boolean
          payload?: NonNullable<Json>
          processed_units?: number
          progress_percent?: number
          queue_name?: string
          scheduled_at?: string
          started_at?: string | null
          status?: string
          timeout_seconds?: number
          total_units?: number
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "background_jobs_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "background_jobs_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      branches: {
        Row: {
          address: string | null
          code: string | null
          created_at: string
          id: string
          is_active: boolean
          name: string
          organization_id: string
          phone: string | null
        }
        ComputedFields: never
        Insert: {
          address?: string | null
          code?: string | null
          created_at?: string
          id?: string
          is_active?: boolean
          name: string
          organization_id: string
          phone?: string | null
        }
        Update: {
          address?: string | null
          code?: string | null
          created_at?: string
          id?: string
          is_active?: boolean
          name?: string
          organization_id?: string
          phone?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "branches_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      categories: {
        Row: {
          code: string | null
          created_at: string
          description: string | null
          id: string
          is_active: boolean
          name: string
          organization_id: string
          parent_id: string | null
          sort_order: number
        }
        ComputedFields: never
        Insert: {
          code?: string | null
          created_at?: string
          description?: string | null
          id?: string
          is_active?: boolean
          name: string
          organization_id: string
          parent_id?: string | null
          sort_order?: number
        }
        Update: {
          code?: string | null
          created_at?: string
          description?: string | null
          id?: string
          is_active?: boolean
          name?: string
          organization_id?: string
          parent_id?: string | null
          sort_order?: number
        }
        Relationships: [
          {
            foreignKeyName: "categories_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "categories_parent_id_fkey"
            columns: ["parent_id"]
            isOneToOne: false
            referencedRelation: "categories"
            referencedColumns: ["id"]
          },
        ]
      }
      central_synonym_dictionary: {
        Row: {
          canonical_field: string
          created_at: string
          created_by: string | null
          id: string
          locale: string
          normalization_version: number
          normalized_header: string
          organization_id: string
          profile_id: string | null
          source_header: string
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          canonical_field: string
          created_at?: string
          created_by?: string | null
          id?: string
          locale?: string
          normalization_version?: number
          normalized_header: string
          organization_id: string
          profile_id?: string | null
          source_header: string
          updated_at?: string
        }
        Update: {
          canonical_field?: string
          created_at?: string
          created_by?: string | null
          id?: string
          locale?: string
          normalization_version?: number
          normalized_header?: string
          organization_id?: string
          profile_id?: string | null
          source_header?: string
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "central_synonym_dictionary_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "central_synonym_dictionary_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "central_synonym_dictionary_profile_id_fkey"
            columns: ["profile_id"]
            isOneToOne: false
            referencedRelation: "import_profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      customer_addresses: {
        Row: {
          address_line1: string
          address_line2: string | null
          city: string
          country: string
          created_at: string
          customer_id: string
          delivery_instructions: string | null
          id: string
          is_default: boolean
          label: string
          organization_id: string
          phone: string
          postal_code: string | null
          recipient_name: string
          region: string | null
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          address_line1: string
          address_line2?: string | null
          city: string
          country?: string
          created_at?: string
          customer_id: string
          delivery_instructions?: string | null
          id?: string
          is_default?: boolean
          label: string
          organization_id: string
          phone: string
          postal_code?: string | null
          recipient_name: string
          region?: string | null
          updated_at?: string
        }
        Update: {
          address_line1?: string
          address_line2?: string | null
          city?: string
          country?: string
          created_at?: string
          customer_id?: string
          delivery_instructions?: string | null
          id?: string
          is_default?: boolean
          label?: string
          organization_id?: string
          phone?: string
          postal_code?: string | null
          recipient_name?: string
          region?: string | null
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "customer_addresses_customer_id_fkey"
            columns: ["customer_id"]
            isOneToOne: false
            referencedRelation: "customers"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_addresses_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      customer_company_contacts: {
        Row: {
          created_at: string
          created_by: string | null
          customer_id: string
          department: string | null
          email: string | null
          full_name: string
          id: string
          is_primary: boolean
          job_title: string | null
          organization_id: string
          phone: string
          updated_at: string
          updated_by: string | null
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          created_by?: string | null
          customer_id: string
          department?: string | null
          email?: string | null
          full_name: string
          id?: string
          is_primary?: boolean
          job_title?: string | null
          organization_id: string
          phone: string
          updated_at?: string
          updated_by?: string | null
        }
        Update: {
          created_at?: string
          created_by?: string | null
          customer_id?: string
          department?: string | null
          email?: string | null
          full_name?: string
          id?: string
          is_primary?: boolean
          job_title?: string | null
          organization_id?: string
          phone?: string
          updated_at?: string
          updated_by?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "customer_company_contacts_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_company_contacts_customer_id_fkey"
            columns: ["customer_id"]
            isOneToOne: false
            referencedRelation: "customers"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_company_contacts_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_company_contacts_updated_by_fkey"
            columns: ["updated_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      customer_invoice_items: {
        Row: {
          created_at: string
          description: string
          id: string
          invoice_id: string
          item_code: string | null
          line_total: number
          organization_id: string
          product_id: string | null
          quantity: number
          unit: string | null
          unit_price: number
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          description: string
          id?: string
          invoice_id: string
          item_code?: string | null
          line_total: number
          organization_id: string
          product_id?: string | null
          quantity: number
          unit?: string | null
          unit_price: number
        }
        Update: {
          created_at?: string
          description?: string
          id?: string
          invoice_id?: string
          item_code?: string | null
          line_total?: number
          organization_id?: string
          product_id?: string | null
          quantity?: number
          unit?: string | null
          unit_price?: number
        }
        Relationships: [
          {
            foreignKeyName: "customer_invoice_items_invoice_id_fkey"
            columns: ["invoice_id"]
            isOneToOne: false
            referencedRelation: "customer_invoices"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_invoice_items_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_invoice_items_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
        ]
      }
      customer_invoices: {
        Row: {
          created_at: string
          currency: string
          customer_id: string
          due_at: string | null
          id: string
          invoice_number: string
          issued_at: string
          order_id: string
          organization_id: string
          status: string
          subtotal: number
          tax_amount: number
          total_amount: number
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          currency?: string
          customer_id: string
          due_at?: string | null
          id?: string
          invoice_number: string
          issued_at?: string
          order_id: string
          organization_id: string
          status?: string
          subtotal?: number
          tax_amount?: number
          total_amount?: number
        }
        Update: {
          created_at?: string
          currency?: string
          customer_id?: string
          due_at?: string | null
          id?: string
          invoice_number?: string
          issued_at?: string
          order_id?: string
          organization_id?: string
          status?: string
          subtotal?: number
          tax_amount?: number
          total_amount?: number
        }
        Relationships: [
          {
            foreignKeyName: "customer_invoices_customer_id_fkey"
            columns: ["customer_id"]
            isOneToOne: false
            referencedRelation: "customers"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_invoices_order_id_fkey"
            columns: ["order_id"]
            isOneToOne: true
            referencedRelation: "orders"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_invoices_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      customer_payments: {
        Row: {
          amount: number
          created_at: string
          created_by: string | null
          customer_id: string
          id: string
          invoice_id: string
          notes: string | null
          organization_id: string
          paid_at: string
          payment_method: string
          reference: string | null
        }
        ComputedFields: never
        Insert: {
          amount: number
          created_at?: string
          created_by?: string | null
          customer_id: string
          id?: string
          invoice_id: string
          notes?: string | null
          organization_id: string
          paid_at?: string
          payment_method: string
          reference?: string | null
        }
        Update: {
          amount?: number
          created_at?: string
          created_by?: string | null
          customer_id?: string
          id?: string
          invoice_id?: string
          notes?: string | null
          organization_id?: string
          paid_at?: string
          payment_method?: string
          reference?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "customer_payments_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_payments_customer_id_fkey"
            columns: ["customer_id"]
            isOneToOne: false
            referencedRelation: "customers"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_payments_invoice_id_fkey"
            columns: ["invoice_id"]
            isOneToOne: false
            referencedRelation: "customer_invoices"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customer_payments_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      customers: {
        Row: {
          address: string | null
          approved_at: string | null
          business_name: string
          contact_name: string | null
          created_at: string
          credit_limit: number | null
          current_balance: number | null
          customer_code: string
          email: string | null
          id: string
          organization_id: string
          phone: string | null
          profile_id: string | null
          status: string
          tier: string
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          address?: string | null
          approved_at?: string | null
          business_name: string
          contact_name?: string | null
          created_at?: string
          credit_limit?: number | null
          current_balance?: number | null
          customer_code: string
          email?: string | null
          id?: string
          organization_id: string
          phone?: string | null
          profile_id?: string | null
          status?: string
          tier?: string
          updated_at?: string
        }
        Update: {
          address?: string | null
          approved_at?: string | null
          business_name?: string
          contact_name?: string | null
          created_at?: string
          credit_limit?: number | null
          current_balance?: number | null
          customer_code?: string
          email?: string | null
          id?: string
          organization_id?: string
          phone?: string | null
          profile_id?: string | null
          status?: string
          tier?: string
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "customers_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "customers_profile_id_fkey"
            columns: ["profile_id"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      import_job_rows: {
        Row: {
          created_at: string
          data: Json | null
          errors: Json | null
          id: string
          import_job_id: string
          row_number: number
          status: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          data?: Json | null
          errors?: Json | null
          id?: string
          import_job_id: string
          row_number: number
          status?: string
        }
        Update: {
          created_at?: string
          data?: Json | null
          errors?: Json | null
          id?: string
          import_job_id?: string
          row_number?: number
          status?: string
        }
        Relationships: [
          {
            foreignKeyName: "import_job_rows_import_job_id_fkey"
            columns: ["import_job_id"]
            isOneToOne: false
            referencedRelation: "import_jobs"
            referencedColumns: ["id"]
          },
        ]
      }
      import_jobs: {
        Row: {
          completed_at: string | null
          created_at: string
          created_by: string | null
          data_quality_score: number | null
          error_summary: Json | null
          failed_rows: number | null
          file_hash: string | null
          file_name: string | null
          file_size: number | null
          id: string
          job_type: string
          merge_strategy: string
          organization_id: string | null
          period_key: string | null
          processed_rows: number | null
          profile_id: string | null
          profile_version: number | null
          purge_status: string
          quality_breakdown: NonNullable<Json>
          raw_file_retained: boolean
          retention_expires_at: string | null
          review_required: boolean
          source_system: string
          status: string
          success_rows: number | null
          total_rows: number | null
          upload_session_id: string | null
        }
        ComputedFields: never
        Insert: {
          completed_at?: string | null
          created_at?: string
          created_by?: string | null
          data_quality_score?: number | null
          error_summary?: Json | null
          failed_rows?: number | null
          file_hash?: string | null
          file_name?: string | null
          file_size?: number | null
          id?: string
          job_type: string
          merge_strategy?: string
          organization_id?: string | null
          period_key?: string | null
          processed_rows?: number | null
          profile_id?: string | null
          profile_version?: number | null
          purge_status?: string
          quality_breakdown?: NonNullable<Json>
          raw_file_retained?: boolean
          retention_expires_at?: string | null
          review_required?: boolean
          source_system?: string
          status?: string
          success_rows?: number | null
          total_rows?: number | null
          upload_session_id?: string | null
        }
        Update: {
          completed_at?: string | null
          created_at?: string
          created_by?: string | null
          data_quality_score?: number | null
          error_summary?: Json | null
          failed_rows?: number | null
          file_hash?: string | null
          file_name?: string | null
          file_size?: number | null
          id?: string
          job_type?: string
          merge_strategy?: string
          organization_id?: string | null
          period_key?: string | null
          processed_rows?: number | null
          profile_id?: string | null
          profile_version?: number | null
          purge_status?: string
          quality_breakdown?: NonNullable<Json>
          raw_file_retained?: boolean
          retention_expires_at?: string | null
          review_required?: boolean
          source_system?: string
          status?: string
          success_rows?: number | null
          total_rows?: number | null
          upload_session_id?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "import_jobs_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_jobs_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_jobs_profile_id_fkey"
            columns: ["profile_id"]
            isOneToOne: false
            referencedRelation: "import_profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_jobs_upload_session_id_fkey"
            columns: ["upload_session_id"]
            isOneToOne: false
            referencedRelation: "import_upload_sessions"
            referencedColumns: ["id"]
          },
        ]
      }
      import_profiles: {
        Row: {
          created_at: string
          created_by: string | null
          date_rules: NonNullable<Json>
          id: string
          ignored_columns: NonNullable<Json>
          is_full_dataset: boolean
          matching_key: string
          merge_strategy: string
          optional_columns: NonNullable<Json>
          organization_id: string
          profile_name: string
          published_at: string | null
          report_type: string
          required_columns: NonNullable<Json>
          source: string
          status: string
          synonyms: NonNullable<Json>
          transformation_rules: NonNullable<Json>
          updated_at: string
          validation_rules: NonNullable<Json>
          version: number
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          created_by?: string | null
          date_rules?: NonNullable<Json>
          id?: string
          ignored_columns?: NonNullable<Json>
          is_full_dataset?: boolean
          matching_key?: string
          merge_strategy?: string
          optional_columns?: NonNullable<Json>
          organization_id: string
          profile_name: string
          published_at?: string | null
          report_type: string
          required_columns?: NonNullable<Json>
          source?: string
          status?: string
          synonyms?: NonNullable<Json>
          transformation_rules?: NonNullable<Json>
          updated_at?: string
          validation_rules?: NonNullable<Json>
          version?: number
        }
        Update: {
          created_at?: string
          created_by?: string | null
          date_rules?: NonNullable<Json>
          id?: string
          ignored_columns?: NonNullable<Json>
          is_full_dataset?: boolean
          matching_key?: string
          merge_strategy?: string
          optional_columns?: NonNullable<Json>
          organization_id?: string
          profile_name?: string
          published_at?: string | null
          report_type?: string
          required_columns?: NonNullable<Json>
          source?: string
          status?: string
          synonyms?: NonNullable<Json>
          transformation_rules?: NonNullable<Json>
          updated_at?: string
          validation_rules?: NonNullable<Json>
          version?: number
        }
        Relationships: [
          {
            foreignKeyName: "import_profiles_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_profiles_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      import_upload_chunks: {
        Row: {
          byte_offset: number
          byte_size: number
          chunk_hash: string
          chunk_number: number
          id: string
          organization_id: string
          session_id: string
          verified_at: string
        }
        ComputedFields: never
        Insert: {
          byte_offset: number
          byte_size: number
          chunk_hash: string
          chunk_number: number
          id?: string
          organization_id: string
          session_id: string
          verified_at?: string
        }
        Update: {
          byte_offset?: number
          byte_size?: number
          chunk_hash?: string
          chunk_number?: number
          id?: string
          organization_id?: string
          session_id?: string
          verified_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "import_upload_chunks_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_upload_chunks_session_id_fkey"
            columns: ["session_id"]
            isOneToOne: false
            referencedRelation: "import_upload_sessions"
            referencedColumns: ["id"]
          },
        ]
      }
      import_upload_sessions: {
        Row: {
          chunk_size_bytes: number
          created_at: string
          created_by: string | null
          extraction_status: string
          file_hash: string
          file_name: string
          file_size: number
          file_type: string
          id: string
          import_job_id: string | null
          organization_id: string
          period_key: string | null
          profile_id: string | null
          profile_version: number | null
          purge_status: string
          purged_at: string | null
          raw_file_retained: boolean
          retention_expires_at: string
          status: string
          total_chunks: number
          updated_at: string
          verified_chunks: number
        }
        ComputedFields: never
        Insert: {
          chunk_size_bytes?: number
          created_at?: string
          created_by?: string | null
          extraction_status?: string
          file_hash: string
          file_name: string
          file_size: number
          file_type: string
          id?: string
          import_job_id?: string | null
          organization_id: string
          period_key?: string | null
          profile_id?: string | null
          profile_version?: number | null
          purge_status?: string
          purged_at?: string | null
          raw_file_retained?: boolean
          retention_expires_at?: string
          status?: string
          total_chunks?: number
          updated_at?: string
          verified_chunks?: number
        }
        Update: {
          chunk_size_bytes?: number
          created_at?: string
          created_by?: string | null
          extraction_status?: string
          file_hash?: string
          file_name?: string
          file_size?: number
          file_type?: string
          id?: string
          import_job_id?: string | null
          organization_id?: string
          period_key?: string | null
          profile_id?: string | null
          profile_version?: number | null
          purge_status?: string
          purged_at?: string | null
          raw_file_retained?: boolean
          retention_expires_at?: string
          status?: string
          total_chunks?: number
          updated_at?: string
          verified_chunks?: number
        }
        Relationships: [
          {
            foreignKeyName: "import_upload_sessions_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_upload_sessions_import_job_id_fkey"
            columns: ["import_job_id"]
            isOneToOne: false
            referencedRelation: "import_jobs"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_upload_sessions_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "import_upload_sessions_profile_id_fkey"
            columns: ["profile_id"]
            isOneToOne: false
            referencedRelation: "import_profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      inventory_balances: {
        Row: {
          created_at: string
          id: string
          last_movement_at: string | null
          product_id: string
          quantity_available: number | null
          quantity_on_hand: number
          quantity_reserved: number
          reorder_point: number | null
          updated_at: string
          warehouse_id: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          id?: string
          last_movement_at?: string | null
          product_id: string
          quantity_available?: never
          quantity_on_hand?: number
          quantity_reserved?: number
          reorder_point?: number | null
          updated_at?: string
          warehouse_id: string
        }
        Update: {
          created_at?: string
          id?: string
          last_movement_at?: string | null
          product_id?: string
          quantity_available?: never
          quantity_on_hand?: number
          quantity_reserved?: number
          reorder_point?: number | null
          updated_at?: string
          warehouse_id?: string
        }
        Relationships: [
          {
            foreignKeyName: "inventory_balances_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_balances_warehouse_id_fkey"
            columns: ["warehouse_id"]
            isOneToOne: false
            referencedRelation: "warehouses"
            referencedColumns: ["id"]
          },
        ]
      }
      inventory_movements: {
        Row: {
          balance_after: number | null
          created_at: string
          created_by: string | null
          id: string
          movement_type: string
          product_id: string
          quantity: number
          reason: string | null
          reference_id: string | null
          reference_type: string | null
          warehouse_id: string
        }
        ComputedFields: never
        Insert: {
          balance_after?: number | null
          created_at?: string
          created_by?: string | null
          id?: string
          movement_type: string
          product_id: string
          quantity: number
          reason?: string | null
          reference_id?: string | null
          reference_type?: string | null
          warehouse_id: string
        }
        Update: {
          balance_after?: number | null
          created_at?: string
          created_by?: string | null
          id?: string
          movement_type?: string
          product_id?: string
          quantity?: number
          reason?: string | null
          reference_id?: string | null
          reference_type?: string | null
          warehouse_id?: string
        }
        Relationships: [
          {
            foreignKeyName: "inventory_movements_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_movements_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_movements_warehouse_id_fkey"
            columns: ["warehouse_id"]
            isOneToOne: false
            referencedRelation: "warehouses"
            referencedColumns: ["id"]
          },
        ]
      }
      inventory_reconciliation_items: {
        Row: {
          created_at: string
          difference: number | null
          id: string
          imported_quantity: number | null
          item_code: string
          live_quantity: number | null
          notes: NonNullable<Json>
          organization_id: string
          outcome: string
          product_id: string | null
          run_id: string
          snapshot_row_id: string | null
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          difference?: number | null
          id?: string
          imported_quantity?: number | null
          item_code: string
          live_quantity?: number | null
          notes?: NonNullable<Json>
          organization_id: string
          outcome: string
          product_id?: string | null
          run_id: string
          snapshot_row_id?: string | null
        }
        Update: {
          created_at?: string
          difference?: number | null
          id?: string
          imported_quantity?: number | null
          item_code?: string
          live_quantity?: number | null
          notes?: NonNullable<Json>
          organization_id?: string
          outcome?: string
          product_id?: string | null
          run_id?: string
          snapshot_row_id?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "inventory_reconciliation_items_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_reconciliation_items_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_reconciliation_items_run_id_fkey"
            columns: ["run_id"]
            isOneToOne: false
            referencedRelation: "inventory_reconciliation_runs"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_reconciliation_items_snapshot_row_id_fkey"
            columns: ["snapshot_row_id"]
            isOneToOne: false
            referencedRelation: "onyx_snapshot_rows"
            referencedColumns: ["id"]
          },
        ]
      }
      inventory_reconciliation_runs: {
        Row: {
          changed_count: number
          completed_at: string | null
          created_at: string
          created_by: string | null
          error_summary: NonNullable<Json>
          id: string
          invalid_count: number
          matched_count: number
          new_count: number
          organization_id: string
          snapshot_id: string
          source_row_count: number
          started_at: string
          status: string
        }
        ComputedFields: never
        Insert: {
          changed_count?: number
          completed_at?: string | null
          created_at?: string
          created_by?: string | null
          error_summary?: NonNullable<Json>
          id?: string
          invalid_count?: number
          matched_count?: number
          new_count?: number
          organization_id: string
          snapshot_id: string
          source_row_count?: number
          started_at?: string
          status?: string
        }
        Update: {
          changed_count?: number
          completed_at?: string | null
          created_at?: string
          created_by?: string | null
          error_summary?: NonNullable<Json>
          id?: string
          invalid_count?: number
          matched_count?: number
          new_count?: number
          organization_id?: string
          snapshot_id?: string
          source_row_count?: number
          started_at?: string
          status?: string
        }
        Relationships: [
          {
            foreignKeyName: "inventory_reconciliation_runs_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_reconciliation_runs_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "inventory_reconciliation_runs_snapshot_id_fkey"
            columns: ["snapshot_id"]
            isOneToOne: false
            referencedRelation: "onyx_snapshots"
            referencedColumns: ["id"]
          },
        ]
      }
      notifications: {
        Row: {
          body: string | null
          created_at: string
          id: string
          is_read: boolean
          organization_id: string | null
          profile_id: string | null
          title: string
          type: string
        }
        ComputedFields: never
        Insert: {
          body?: string | null
          created_at?: string
          id?: string
          is_read?: boolean
          organization_id?: string | null
          profile_id?: string | null
          title: string
          type?: string
        }
        Update: {
          body?: string | null
          created_at?: string
          id?: string
          is_read?: boolean
          organization_id?: string | null
          profile_id?: string | null
          title?: string
          type?: string
        }
        Relationships: [
          {
            foreignKeyName: "notifications_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "notifications_profile_id_fkey"
            columns: ["profile_id"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      onyx_snapshot_rows: {
        Row: {
          canonical_key: string | null
          created_at: string
          data: NonNullable<Json>
          errors: NonNullable<Json>
          id: string
          organization_id: string
          row_hash: string
          row_number: number
          snapshot_id: string
          status: string
        }
        ComputedFields: never
        Insert: {
          canonical_key?: string | null
          created_at?: string
          data?: NonNullable<Json>
          errors?: NonNullable<Json>
          id?: string
          organization_id: string
          row_hash: string
          row_number: number
          snapshot_id: string
          status: string
        }
        Update: {
          canonical_key?: string | null
          created_at?: string
          data?: NonNullable<Json>
          errors?: NonNullable<Json>
          id?: string
          organization_id?: string
          row_hash?: string
          row_number?: number
          snapshot_id?: string
          status?: string
        }
        Relationships: [
          {
            foreignKeyName: "onyx_snapshot_rows_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "onyx_snapshot_rows_snapshot_id_fkey"
            columns: ["snapshot_id"]
            isOneToOne: false
            referencedRelation: "onyx_snapshots"
            referencedColumns: ["id"]
          },
        ]
      }
      onyx_snapshots: {
        Row: {
          created_at: string
          created_by: string | null
          data_quality_score: number
          id: string
          metrics: NonNullable<Json>
          normalization_version: number
          organization_id: string
          period_key: string | null
          profile_id: string | null
          profile_version: number | null
          quality_breakdown: NonNullable<Json>
          report_type: string
          row_count: number
          snapshot_version: number
          source_file_hash: string
          source_file_name: string | null
          source_import_job_id: string
          status: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          created_by?: string | null
          data_quality_score: number
          id?: string
          metrics?: NonNullable<Json>
          normalization_version?: number
          organization_id: string
          period_key?: string | null
          profile_id?: string | null
          profile_version?: number | null
          quality_breakdown?: NonNullable<Json>
          report_type: string
          row_count?: number
          snapshot_version?: number
          source_file_hash: string
          source_file_name?: string | null
          source_import_job_id: string
          status?: string
        }
        Update: {
          created_at?: string
          created_by?: string | null
          data_quality_score?: number
          id?: string
          metrics?: NonNullable<Json>
          normalization_version?: number
          organization_id?: string
          period_key?: string | null
          profile_id?: string | null
          profile_version?: number | null
          quality_breakdown?: NonNullable<Json>
          report_type?: string
          row_count?: number
          snapshot_version?: number
          source_file_hash?: string
          source_file_name?: string | null
          source_import_job_id?: string
          status?: string
        }
        Relationships: [
          {
            foreignKeyName: "onyx_snapshots_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "onyx_snapshots_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "onyx_snapshots_profile_id_fkey"
            columns: ["profile_id"]
            isOneToOne: false
            referencedRelation: "import_profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "onyx_snapshots_source_import_job_id_fkey"
            columns: ["source_import_job_id"]
            isOneToOne: false
            referencedRelation: "import_jobs"
            referencedColumns: ["id"]
          },
        ]
      }
      order_items: {
        Row: {
          adjusted_at: string | null
          adjusted_by: string | null
          approved_quantity: number
          approved_unit_price: number
          created_at: string
          discount_snapshot: number
          id: string
          item_code: string | null
          line_total: number
          order_id: string
          price_override_reason: string | null
          product_id: string | null
          product_name_snapshot: string
          proposed_price_reason: string | null
          proposed_quantity: number | null
          proposed_unit_price: number | null
          quantity: number
          requested_quantity: number
          unit_price_snapshot: number
          unit_snapshot: string | null
        }
        ComputedFields: never
        Insert: {
          adjusted_at?: string | null
          adjusted_by?: string | null
          approved_quantity: number
          approved_unit_price: number
          created_at?: string
          discount_snapshot?: number
          id?: string
          item_code?: string | null
          line_total?: number
          order_id: string
          price_override_reason?: string | null
          product_id?: string | null
          product_name_snapshot: string
          proposed_price_reason?: string | null
          proposed_quantity?: number | null
          proposed_unit_price?: number | null
          quantity?: number
          requested_quantity: number
          unit_price_snapshot?: number
          unit_snapshot?: string | null
        }
        Update: {
          adjusted_at?: string | null
          adjusted_by?: string | null
          approved_quantity?: number
          approved_unit_price?: number
          created_at?: string
          discount_snapshot?: number
          id?: string
          item_code?: string | null
          line_total?: number
          order_id?: string
          price_override_reason?: string | null
          product_id?: string | null
          product_name_snapshot?: string
          proposed_price_reason?: string | null
          proposed_quantity?: number | null
          proposed_unit_price?: number | null
          quantity?: number
          requested_quantity?: number
          unit_price_snapshot?: number
          unit_snapshot?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "order_items_adjusted_by_fkey"
            columns: ["adjusted_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "order_items_order_id_fkey"
            columns: ["order_id"]
            isOneToOne: false
            referencedRelation: "orders"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "order_items_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
        ]
      }
      order_status_history: {
        Row: {
          changed_by: string | null
          created_at: string
          from_status: string | null
          id: string
          notes: string | null
          order_id: string
          to_status: string
        }
        ComputedFields: never
        Insert: {
          changed_by?: string | null
          created_at?: string
          from_status?: string | null
          id?: string
          notes?: string | null
          order_id: string
          to_status: string
        }
        Update: {
          changed_by?: string | null
          created_at?: string
          from_status?: string | null
          id?: string
          notes?: string | null
          order_id?: string
          to_status?: string
        }
        Relationships: [
          {
            foreignKeyName: "order_status_history_changed_by_fkey"
            columns: ["changed_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "order_status_history_order_id_fkey"
            columns: ["order_id"]
            isOneToOne: false
            referencedRelation: "orders"
            referencedColumns: ["id"]
          },
        ]
      }
      orders: {
        Row: {
          admin_adjusted_at: string | null
          business_name_snapshot: string | null
          contact_name_snapshot: string | null
          created_at: string
          created_by: string | null
          customer_adjustment_note: string | null
          customer_confirmed_at: string | null
          customer_id: string
          customer_payment_requested_at: string | null
          delivery_address_fingerprint: string | null
          delivery_address_id: string | null
          delivery_address_snapshot: Json | null
          id: string
          idempotency_key: string | null
          idempotency_payload_hash: string | null
          notes: string | null
          order_number: string
          organization_id: string
          payment_request_status: string
          payment_terms: string
          phone_snapshot: string | null
          quantity_review_required: boolean
          status: string
          total_amount: number
          total_items: number
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          admin_adjusted_at?: string | null
          business_name_snapshot?: string | null
          contact_name_snapshot?: string | null
          created_at?: string
          created_by?: string | null
          customer_adjustment_note?: string | null
          customer_confirmed_at?: string | null
          customer_id: string
          customer_payment_requested_at?: string | null
          delivery_address_fingerprint?: string | null
          delivery_address_id?: string | null
          delivery_address_snapshot?: Json | null
          id?: string
          idempotency_key?: string | null
          idempotency_payload_hash?: string | null
          notes?: string | null
          order_number: string
          organization_id: string
          payment_request_status?: string
          payment_terms?: string
          phone_snapshot?: string | null
          quantity_review_required?: boolean
          status?: string
          total_amount?: number
          total_items?: number
          updated_at?: string
        }
        Update: {
          admin_adjusted_at?: string | null
          business_name_snapshot?: string | null
          contact_name_snapshot?: string | null
          created_at?: string
          created_by?: string | null
          customer_adjustment_note?: string | null
          customer_confirmed_at?: string | null
          customer_id?: string
          customer_payment_requested_at?: string | null
          delivery_address_fingerprint?: string | null
          delivery_address_id?: string | null
          delivery_address_snapshot?: Json | null
          id?: string
          idempotency_key?: string | null
          idempotency_payload_hash?: string | null
          notes?: string | null
          order_number?: string
          organization_id?: string
          payment_request_status?: string
          payment_terms?: string
          phone_snapshot?: string | null
          quantity_review_required?: boolean
          status?: string
          total_amount?: number
          total_items?: number
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "orders_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "orders_customer_id_fkey"
            columns: ["customer_id"]
            isOneToOne: false
            referencedRelation: "customers"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "orders_delivery_address_id_fkey"
            columns: ["delivery_address_id"]
            isOneToOne: false
            referencedRelation: "customer_addresses"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "orders_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      organizations: {
        Row: {
          address: string | null
          created_at: string
          currency: string
          email: string | null
          id: string
          is_active: boolean
          legal_name: string | null
          logo_url: string | null
          name: string
          phone: string | null
          tax_number: string | null
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          address?: string | null
          created_at?: string
          currency?: string
          email?: string | null
          id?: string
          is_active?: boolean
          legal_name?: string | null
          logo_url?: string | null
          name: string
          phone?: string | null
          tax_number?: string | null
          updated_at?: string
        }
        Update: {
          address?: string | null
          created_at?: string
          currency?: string
          email?: string | null
          id?: string
          is_active?: boolean
          legal_name?: string | null
          logo_url?: string | null
          name?: string
          phone?: string | null
          tax_number?: string | null
          updated_at?: string
        }
        Relationships: []
      }
      outbox_events: {
        Row: {
          aggregate_id: string | null
          attempts: number
          created_at: string
          dead_letter_at: string | null
          error_class: string | null
          event_key: string | null
          event_type: string
          id: string
          idempotency_key: string | null
          last_attempt_at: string | null
          last_error: Json | null
          locked_at: string | null
          locked_by: string | null
          next_attempt_at: string
          organization_id: string | null
          payload: Json | null
          payload_schema_version: number
          processed_at: string | null
          provider_reference: string | null
          status: string
        }
        ComputedFields: never
        Insert: {
          aggregate_id?: string | null
          attempts?: number
          created_at?: string
          dead_letter_at?: string | null
          error_class?: string | null
          event_key?: string | null
          event_type: string
          id?: string
          idempotency_key?: string | null
          last_attempt_at?: string | null
          last_error?: Json | null
          locked_at?: string | null
          locked_by?: string | null
          next_attempt_at?: string
          organization_id?: string | null
          payload?: Json | null
          payload_schema_version?: number
          processed_at?: string | null
          provider_reference?: string | null
          status?: string
        }
        Update: {
          aggregate_id?: string | null
          attempts?: number
          created_at?: string
          dead_letter_at?: string | null
          error_class?: string | null
          event_key?: string | null
          event_type?: string
          id?: string
          idempotency_key?: string | null
          last_attempt_at?: string | null
          last_error?: Json | null
          locked_at?: string | null
          locked_by?: string | null
          next_attempt_at?: string
          organization_id?: string | null
          payload?: Json | null
          payload_schema_version?: number
          processed_at?: string | null
          provider_reference?: string | null
          status?: string
        }
        Relationships: [
          {
            foreignKeyName: "outbox_events_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      price_change_log: {
        Row: {
          changed_by: string | null
          created_at: string
          id: string
          new_price: number | null
          old_price: number | null
          product_id: string | null
          reason: string | null
        }
        ComputedFields: never
        Insert: {
          changed_by?: string | null
          created_at?: string
          id?: string
          new_price?: number | null
          old_price?: number | null
          product_id?: string | null
          reason?: string | null
        }
        Update: {
          changed_by?: string | null
          created_at?: string
          id?: string
          new_price?: number | null
          old_price?: number | null
          product_id?: string | null
          reason?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "price_change_log_changed_by_fkey"
            columns: ["changed_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "price_change_log_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
        ]
      }
      pricing_rule_approval_context: {
        Row: {
          actor_id: string
          created_at: string
          rule_id: string
          transaction_id: number
        }
        ComputedFields: never
        Insert: {
          actor_id: string
          created_at?: string
          rule_id: string
          transaction_id: number
        }
        Update: {
          actor_id?: string
          created_at?: string
          rule_id?: string
          transaction_id?: number
        }
        Relationships: [
          {
            foreignKeyName: "pricing_rule_approval_context_actor_id_fkey"
            columns: ["actor_id"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "pricing_rule_approval_context_rule_id_fkey"
            columns: ["rule_id"]
            isOneToOne: false
            referencedRelation: "pricing_rules"
            referencedColumns: ["id"]
          },
        ]
      }
      pricing_rules: {
        Row: {
          adjustment_type: string
          adjustment_value: number
          approval_note: string | null
          approved_at: string | null
          approved_by: string | null
          base_source: string
          base_type: string
          calculation_method: string
          created_at: string
          effective_from: string | null
          effective_until: string | null
          id: string
          is_active: boolean
          manually_locked: boolean
          max_price: number | null
          min_price: number | null
          min_quantity: number
          name: string
          organization_id: string
          priority: number
          requires_approval: boolean
          scope_type: string
          scope_value: string | null
          submitted_by: string | null
          target_tier: string
          updated_at: string
          version: number
        }
        ComputedFields: never
        Insert: {
          adjustment_type?: string
          adjustment_value?: number
          approval_note?: string | null
          approved_at?: string | null
          approved_by?: string | null
          base_source?: string
          base_type?: string
          calculation_method?: string
          created_at?: string
          effective_from?: string | null
          effective_until?: string | null
          id?: string
          is_active?: boolean
          manually_locked?: boolean
          max_price?: number | null
          min_price?: number | null
          min_quantity?: number
          name: string
          organization_id: string
          priority?: number
          requires_approval?: boolean
          scope_type?: string
          scope_value?: string | null
          submitted_by?: string | null
          target_tier?: string
          updated_at?: string
          version?: number
        }
        Update: {
          adjustment_type?: string
          adjustment_value?: number
          approval_note?: string | null
          approved_at?: string | null
          approved_by?: string | null
          base_source?: string
          base_type?: string
          calculation_method?: string
          created_at?: string
          effective_from?: string | null
          effective_until?: string | null
          id?: string
          is_active?: boolean
          manually_locked?: boolean
          max_price?: number | null
          min_price?: number | null
          min_quantity?: number
          name?: string
          organization_id?: string
          priority?: number
          requires_approval?: boolean
          scope_type?: string
          scope_value?: string | null
          submitted_by?: string | null
          target_tier?: string
          updated_at?: string
          version?: number
        }
        Relationships: [
          {
            foreignKeyName: "pricing_rules_approved_by_fkey"
            columns: ["approved_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "pricing_rules_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "pricing_rules_submitted_by_fkey"
            columns: ["submitted_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      product_media: {
        Row: {
          alt_text: string | null
          created_at: string
          id: string
          is_primary: boolean
          product_id: string
          sort_order: number
          url: string
        }
        ComputedFields: never
        Insert: {
          alt_text?: string | null
          created_at?: string
          id?: string
          is_primary?: boolean
          product_id: string
          sort_order?: number
          url: string
        }
        Update: {
          alt_text?: string | null
          created_at?: string
          id?: string
          is_primary?: boolean
          product_id?: string
          sort_order?: number
          url?: string
        }
        Relationships: [
          {
            foreignKeyName: "product_media_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
        ]
      }
      product_prices: {
        Row: {
          created_at: string
          id: string
          is_active: boolean
          min_quantity: number
          price: number
          product_id: string
          tier: string
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          id?: string
          is_active?: boolean
          min_quantity?: number
          price?: number
          product_id: string
          tier?: string
          updated_at?: string
        }
        Update: {
          created_at?: string
          id?: string
          is_active?: boolean
          min_quantity?: number
          price?: number
          product_id?: string
          tier?: string
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "product_prices_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
        ]
      }
      products: {
        Row: {
          barcode: string | null
          base_price: number
          category_id: string | null
          cost_price: number | null
          created_at: string
          description: string | null
          id: string
          image_url: string | null
          item_code: string
          max_stock: number | null
          min_stock: number | null
          name: string
          normalization_version: number
          organization_id: string
          retail_price: number
          search_name_norm: string
          status: string
          unit: string
          updated_at: string
          wholesale_price: number
        }
        ComputedFields: never
        Insert: {
          barcode?: string | null
          base_price?: number
          category_id?: string | null
          cost_price?: number | null
          created_at?: string
          description?: string | null
          id?: string
          image_url?: string | null
          item_code: string
          max_stock?: number | null
          min_stock?: number | null
          name: string
          normalization_version?: number
          organization_id: string
          retail_price?: number
          search_name_norm: string
          status?: string
          unit?: string
          updated_at?: string
          wholesale_price?: number
        }
        Update: {
          barcode?: string | null
          base_price?: number
          category_id?: string | null
          cost_price?: number | null
          created_at?: string
          description?: string | null
          id?: string
          image_url?: string | null
          item_code?: string
          max_stock?: number | null
          min_stock?: number | null
          name?: string
          normalization_version?: number
          organization_id?: string
          retail_price?: number
          search_name_norm?: string
          status?: string
          unit?: string
          updated_at?: string
          wholesale_price?: number
        }
        Relationships: [
          {
            foreignKeyName: "products_category_id_fkey"
            columns: ["category_id"]
            isOneToOne: false
            referencedRelation: "categories"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "products_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      profiles: {
        Row: {
          auth_user_id: string | null
          avatar_url: string | null
          created_at: string
          email: string | null
          full_name: string
          id: string
          is_active: boolean
          organization_id: string | null
          phone: string | null
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          auth_user_id?: string | null
          avatar_url?: string | null
          created_at?: string
          email?: string | null
          full_name: string
          id?: string
          is_active?: boolean
          organization_id?: string | null
          phone?: string | null
          updated_at?: string
        }
        Update: {
          auth_user_id?: string | null
          avatar_url?: string | null
          created_at?: string
          email?: string | null
          full_name?: string
          id?: string
          is_active?: boolean
          organization_id?: string | null
          phone?: string | null
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "profiles_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      promotions: {
        Row: {
          category_ids: string[] | null
          created_at: string
          description: string | null
          discount_type: string
          discount_value: number
          end_date: string
          id: string
          is_active: boolean
          organization_id: string
          product_ids: string[] | null
          start_date: string
          title: string
        }
        ComputedFields: never
        Insert: {
          category_ids?: string[] | null
          created_at?: string
          description?: string | null
          discount_type?: string
          discount_value?: number
          end_date: string
          id?: string
          is_active?: boolean
          organization_id: string
          product_ids?: string[] | null
          start_date: string
          title: string
        }
        Update: {
          category_ids?: string[] | null
          created_at?: string
          description?: string | null
          discount_type?: string
          discount_value?: number
          end_date?: string
          id?: string
          is_active?: boolean
          organization_id?: string
          product_ids?: string[] | null
          start_date?: string
          title?: string
        }
        Relationships: [
          {
            foreignKeyName: "promotions_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      reorder_template_items: {
        Row: {
          created_at: string
          id: string
          item_code: string | null
          organization_id: string
          product_id: string | null
          product_name_snapshot: string
          quantity: number
          template_id: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          id?: string
          item_code?: string | null
          organization_id: string
          product_id?: string | null
          product_name_snapshot: string
          quantity: number
          template_id: string
        }
        Update: {
          created_at?: string
          id?: string
          item_code?: string | null
          organization_id?: string
          product_id?: string | null
          product_name_snapshot?: string
          quantity?: number
          template_id?: string
        }
        Relationships: [
          {
            foreignKeyName: "reorder_template_items_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "reorder_template_items_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "reorder_template_items_template_id_fkey"
            columns: ["template_id"]
            isOneToOne: false
            referencedRelation: "reorder_templates"
            referencedColumns: ["id"]
          },
        ]
      }
      reorder_templates: {
        Row: {
          created_at: string
          customer_id: string
          id: string
          name: string
          organization_id: string
          source_order_id: string | null
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          customer_id: string
          id?: string
          name: string
          organization_id: string
          source_order_id?: string | null
          updated_at?: string
        }
        Update: {
          created_at?: string
          customer_id?: string
          id?: string
          name?: string
          organization_id?: string
          source_order_id?: string | null
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "reorder_templates_customer_id_fkey"
            columns: ["customer_id"]
            isOneToOne: false
            referencedRelation: "customers"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "reorder_templates_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "reorder_templates_source_order_id_fkey"
            columns: ["source_order_id"]
            isOneToOne: false
            referencedRelation: "orders"
            referencedColumns: ["id"]
          },
        ]
      }
      sales_quote_items: {
        Row: {
          created_at: string
          id: string
          item_code: string | null
          organization_id: string
          product_id: string | null
          product_name_snapshot: string
          quote_id: string
          quoted_unit_price: number | null
          requested_quantity: number
          target_unit_price: number | null
          unit_snapshot: string | null
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          id?: string
          item_code?: string | null
          organization_id: string
          product_id?: string | null
          product_name_snapshot: string
          quote_id: string
          quoted_unit_price?: number | null
          requested_quantity: number
          target_unit_price?: number | null
          unit_snapshot?: string | null
        }
        Update: {
          created_at?: string
          id?: string
          item_code?: string | null
          organization_id?: string
          product_id?: string | null
          product_name_snapshot?: string
          quote_id?: string
          quoted_unit_price?: number | null
          requested_quantity?: number
          target_unit_price?: number | null
          unit_snapshot?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "sales_quote_items_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "sales_quote_items_product_id_fkey"
            columns: ["product_id"]
            isOneToOne: false
            referencedRelation: "products"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "sales_quote_items_quote_id_fkey"
            columns: ["quote_id"]
            isOneToOne: false
            referencedRelation: "sales_quotes"
            referencedColumns: ["id"]
          },
        ]
      }
      sales_quotes: {
        Row: {
          created_at: string
          created_by: string | null
          customer_id: string
          id: string
          notes: string | null
          organization_id: string
          quote_number: string
          quoted_at: string | null
          responded_by: string | null
          response_note: string | null
          status: string
          updated_at: string
          valid_until: string | null
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          created_by?: string | null
          customer_id: string
          id?: string
          notes?: string | null
          organization_id: string
          quote_number: string
          quoted_at?: string | null
          responded_by?: string | null
          response_note?: string | null
          status?: string
          updated_at?: string
          valid_until?: string | null
        }
        Update: {
          created_at?: string
          created_by?: string | null
          customer_id?: string
          id?: string
          notes?: string | null
          organization_id?: string
          quote_number?: string
          quoted_at?: string | null
          responded_by?: string | null
          response_note?: string | null
          status?: string
          updated_at?: string
          valid_until?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "sales_quotes_created_by_fkey"
            columns: ["created_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "sales_quotes_customer_id_fkey"
            columns: ["customer_id"]
            isOneToOne: false
            referencedRelation: "customers"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "sales_quotes_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "sales_quotes_responded_by_fkey"
            columns: ["responded_by"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      storefront_publication_config: {
        Row: {
          is_enabled: boolean
          organization_id: string
          singleton: boolean
          updated_at: string
          warehouse_id: string | null
        }
        ComputedFields: never
        Insert: {
          is_enabled?: boolean
          organization_id: string
          singleton?: boolean
          updated_at?: string
          warehouse_id?: string | null
        }
        Update: {
          is_enabled?: boolean
          organization_id?: string
          singleton?: boolean
          updated_at?: string
          warehouse_id?: string | null
        }
        Relationships: [
          {
            foreignKeyName: "storefront_publication_config_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "storefront_publication_config_warehouse_id_fkey"
            columns: ["warehouse_id"]
            isOneToOne: false
            referencedRelation: "warehouses"
            referencedColumns: ["id"]
          },
        ]
      }
      suppliers: {
        Row: {
          address: string | null
          contact_name: string | null
          created_at: string
          email: string | null
          id: string
          name: string
          organization_id: string
          phone: string | null
          status: string
          supplier_code: string
          updated_at: string
        }
        ComputedFields: never
        Insert: {
          address?: string | null
          contact_name?: string | null
          created_at?: string
          email?: string | null
          id?: string
          name: string
          organization_id: string
          phone?: string | null
          status?: string
          supplier_code: string
          updated_at?: string
        }
        Update: {
          address?: string | null
          contact_name?: string | null
          created_at?: string
          email?: string | null
          id?: string
          name?: string
          organization_id?: string
          phone?: string | null
          status?: string
          supplier_code?: string
          updated_at?: string
        }
        Relationships: [
          {
            foreignKeyName: "suppliers_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
      user_roles: {
        Row: {
          created_at: string
          id: string
          profile_id: string
          role: string
        }
        ComputedFields: never
        Insert: {
          created_at?: string
          id?: string
          profile_id: string
          role?: string
        }
        Update: {
          created_at?: string
          id?: string
          profile_id?: string
          role?: string
        }
        Relationships: [
          {
            foreignKeyName: "user_roles_profile_id_fkey"
            columns: ["profile_id"]
            isOneToOne: false
            referencedRelation: "profiles"
            referencedColumns: ["id"]
          },
        ]
      }
      warehouses: {
        Row: {
          branch_id: string | null
          code: string | null
          created_at: string
          id: string
          is_active: boolean
          name: string
          organization_id: string
        }
        ComputedFields: never
        Insert: {
          branch_id?: string | null
          code?: string | null
          created_at?: string
          id?: string
          is_active?: boolean
          name: string
          organization_id: string
        }
        Update: {
          branch_id?: string | null
          code?: string | null
          created_at?: string
          id?: string
          is_active?: boolean
          name?: string
          organization_id?: string
        }
        Relationships: [
          {
            foreignKeyName: "warehouses_branch_id_fkey"
            columns: ["branch_id"]
            isOneToOne: false
            referencedRelation: "branches"
            referencedColumns: ["id"]
          },
          {
            foreignKeyName: "warehouses_organization_id_fkey"
            columns: ["organization_id"]
            isOneToOne: false
            referencedRelation: "organizations"
            referencedColumns: ["id"]
          },
        ]
      }
    }
    Views: {
      [_ in never]: never
    }
    Functions: {
      approve_pricing_rule: {
        Args: { p_approval_note: string; p_rule_id: string }
        Returns: Json
      }
      calculate_active_pricing_rule_price: {
        Args: {
          p_organization_id: string
          p_product_id: string
          p_quantity?: number
          p_tier: string
        }
        Returns: number
      }
      calculate_import_job_quality: {
        Args: { p_job_id: string }
        Returns: Json
      }
      can_manage_finance: { Args: Record<PropertyKey, never>; Returns: boolean }
      can_manage_pricing: { Args: Record<PropertyKey, never>; Returns: boolean }
      can_manage_user_roles: {
        Args: Record<PropertyKey, never>
        Returns: boolean
      }
      claim_background_jobs: {
        Args: { p_limit?: number; p_queue: string; p_worker: string }
        Returns: {
          attempt_count: number
          cancel_requested: boolean
          completed_at: string | null
          created_at: string
          created_by: string | null
          current_stage: string | null
          estimated_seconds_remaining: number | null
          failed_units: number
          id: string
          job_type: string
          last_error: Json | null
          locked_at: string | null
          locked_by: string | null
          max_attempts: number
          memory_budget_mb: number
          organization_id: string
          pause_requested: boolean
          payload: NonNullable<Json>
          processed_units: number
          progress_percent: number
          queue_name: string
          scheduled_at: string
          started_at: string | null
          status: string
          timeout_seconds: number
          total_units: number
          updated_at: string
        }[]
        SetofOptions: {
          from: "*"
          to: "background_jobs"
          isOneToOne: false
          isSetofReturn: true
        }
      }
      create_central_synonym: {
        Args: {
          p_canonical_field: string
          p_locale?: string
          p_profile_id?: string
          p_source_header: string
        }
        Returns: Json
      }
      create_import_job: {
        Args: {
          p_file_hash: string
          p_file_name: string
          p_file_size: number
          p_job_type: string
          p_period_key?: string
          p_profile_id?: string
          p_source_system?: string
        }
        Returns: Json
      }
      create_import_upload_session: {
        Args: { p_job_id: string }
        Returns: Json
      }
      create_staff_order: {
        Args: {
          p_customer_id: string
          p_idempotency_key?: string
          p_items: Json
          p_notes?: string
          p_payment_terms?: string
        }
        Returns: Json
      }
      current_organization_id: {
        Args: Record<PropertyKey, never>
        Returns: string
      }
      current_profile_id: { Args: Record<PropertyKey, never>; Returns: string }
      customer_product_unit_price: {
        Args: {
          p_organization_id: string
          p_product_id: string
          p_quantity: number
          p_tier: string
        }
        Returns: number
      }
      customer_respond_to_quote: {
        Args: { p_accept: boolean; p_quote_id: string }
        Returns: undefined
      }
      delete_customer_address: {
        Args: { p_address_id: string }
        Returns: boolean
      }
      delete_customer_company_contact: {
        Args: { p_contact_id: string }
        Returns: boolean
      }
      ensure_profile: { Args: { _full_name?: string }; Returns: Json }
      fetch_staff_finance_data: {
        Args: Record<PropertyKey, never>
        Returns: Json
      }
      fetch_staff_order_items: {
        Args: { p_order_id: string }
        Returns: {
          adjusted_at: string | null
          adjusted_by: string | null
          approved_quantity: number
          approved_unit_price: number
          created_at: string
          discount_snapshot: number
          id: string
          item_code: string | null
          line_total: number
          order_id: string
          price_override_reason: string | null
          product_id: string | null
          product_name_snapshot: string
          proposed_price_reason: string | null
          proposed_quantity: number | null
          proposed_unit_price: number | null
          quantity: number
          requested_quantity: number
          unit_price_snapshot: number
          unit_snapshot: string | null
        }[]
        SetofOptions: {
          from: "*"
          to: "order_items"
          isOneToOne: false
          isSetofReturn: true
        }
      }
      fetch_staff_orders: {
        Args: Record<PropertyKey, never>
        Returns: {
          admin_adjusted_at: string | null
          business_name_snapshot: string | null
          contact_name_snapshot: string | null
          created_at: string
          created_by: string | null
          customer_adjustment_note: string | null
          customer_confirmed_at: string | null
          customer_id: string
          customer_payment_requested_at: string | null
          delivery_address_fingerprint: string | null
          delivery_address_id: string | null
          delivery_address_snapshot: Json | null
          id: string
          idempotency_key: string | null
          idempotency_payload_hash: string | null
          notes: string | null
          order_number: string
          organization_id: string
          payment_request_status: string
          payment_terms: string
          phone_snapshot: string | null
          quantity_review_required: boolean
          status: string
          total_amount: number
          total_items: number
          updated_at: string
        }[]
        SetofOptions: {
          from: "*"
          to: "orders"
          isOneToOne: false
          isSetofReturn: true
        }
      }
      finalize_import_job:
        | { Args: { p_job_id: string }; Returns: Json }
        | {
            Args: { p_duplicate_action: string; p_job_id: string }
            Returns: Json
          }
      find_import_duplicate: {
        Args: {
          p_file_hash: string
          p_period_key?: string
          p_profile_id?: string
        }
        Returns: Json
      }
      get_current_tenant_context: {
        Args: Record<PropertyKey, never>
        Returns: Json
      }
      get_customer_account_statement: {
        Args: Record<PropertyKey, never>
        Returns: Json
      }
      get_onyx_snapshot_analytics: {
        Args: { p_snapshot_id: string }
        Returns: Json
      }
      get_public_storefront_context: {
        Args: Record<PropertyKey, never>
        Returns: Json
      }
      get_public_storefront_settings: {
        Args: Record<PropertyKey, never>
        Returns: Json
      }
      is_staff: { Args: Record<PropertyKey, never>; Returns: boolean }
      list_organization_user_roles: {
        Args: Record<PropertyKey, never>
        Returns: Json
      }
      normalize_arabic_search: { Args: { p_value: string }; Returns: string }
      place_order: {
        Args: {
          _business_name: string
          _contact_name: string
          _idempotency_key?: string
          _items: Json
          _notes: string
          _payment_terms?: string
          _phone: string
        }
        Returns: Json
      }
      preview_customer_tier_price: {
        Args: {
          p_customer_id: string
          p_product_id: string
          p_quantity: number
        }
        Returns: Json
      }
      preview_order_pricing: { Args: { _items: Json }; Returns: Json }
      public_storefront_organization_id: {
        Args: Record<PropertyKey, never>
        Returns: string
      }
      public_storefront_warehouse_id: {
        Args: Record<PropertyKey, never>
        Returns: string
      }
      record_customer_payment: {
        Args: {
          p_amount: number
          p_invoice_id: string
          p_notes?: string
          p_payment_method: string
          p_reference?: string
        }
        Returns: string
      }
      record_import_upload_chunk: {
        Args: {
          p_byte_offset: number
          p_byte_size: number
          p_chunk_hash: string
          p_chunk_number: number
          p_session_id: string
        }
        Returns: Json
      }
      refresh_product_tier_prices: {
        Args: { p_organization_id: string; p_product_id?: string }
        Returns: undefined
      }
      request_sales_quote: {
        Args: { p_lines: Json; p_notes?: string }
        Returns: string
      }
      reserve_order_inventory: {
        Args: { p_order_id: string }
        Returns: undefined
      }
      respond_to_sales_quote: {
        Args: {
          p_prices: Json
          p_quote_id: string
          p_response_note?: string
          p_valid_until?: string
        }
        Returns: undefined
      }
      review_order_lines: {
        Args: {
          p_action: string
          p_customer_note?: string
          p_lines: Json
          p_order_id: string
        }
        Returns: Json
      }
      run_inventory_reconciliation: {
        Args: { p_snapshot_id: string }
        Returns: Json
      }
      save_customer_address: {
        Args: {
          p_address_id: string
          p_address_line1: string
          p_address_line2: string
          p_city: string
          p_country: string
          p_delivery_instructions: string
          p_is_default: boolean
          p_label: string
          p_phone: string
          p_postal_code: string
          p_recipient_name: string
          p_region: string
        }
        Returns: string
      }
      save_customer_company_contact: {
        Args: {
          p_contact_id: string
          p_department: string
          p_email: string
          p_full_name: string
          p_is_primary: boolean
          p_job_title: string
          p_phone: string
        }
        Returns: string
      }
      save_reorder_template: {
        Args: { p_lines: Json; p_name: string; p_source_order_id?: string }
        Returns: string
      }
      set_organization_user_roles: {
        Args: { p_profile_id: string; p_roles: string[] }
        Returns: Json
      }
      submit_customer_order: {
        Args: {
          _business_name: string
          _contact_name: string
          _delivery_address_id?: string
          _idempotency_key?: string
          _items: Json
          _notes: string
          _payment_terms?: string
          _phone: string
        }
        Returns: Json
      }
      validate_checkout_cart: { Args: { p_items: Json }; Returns: Json }
    }
    Enums: {
      [_ in never]: never
    }
    CompositeTypes: {
      [_ in never]: never
    }
  }
}

type DatabaseWithoutInternals = Omit<Database, "__InternalSupabase">

type DefaultSchema = DatabaseWithoutInternals[Extract<keyof Database, "public">]

export type Tables<
  DefaultSchemaTableNameOrOptions extends
    | keyof (DefaultSchema["Tables"] & DefaultSchema["Views"])
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends (DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof (DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"] &
        DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Views"])
    : never) = never,
> = DefaultSchemaTableNameOrOptions extends {
  schema: keyof DatabaseWithoutInternals
}
  ? (DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"] &
      DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Views"])[TableName] extends {
      Row: infer R
    }
    ? R
    : never
  : DefaultSchemaTableNameOrOptions extends keyof (DefaultSchema["Tables"] &
        DefaultSchema["Views"])
    ? (DefaultSchema["Tables"] &
        DefaultSchema["Views"])[DefaultSchemaTableNameOrOptions] extends {
        Row: infer R
      }
      ? R
      : never
    : never

export type TablesInsert<
  DefaultSchemaTableNameOrOptions extends
    | keyof DefaultSchema["Tables"]
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends (DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"]
    : never) = never,
> = DefaultSchemaTableNameOrOptions extends {
  schema: keyof DatabaseWithoutInternals
}
  ? DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"][TableName] extends {
      Insert: infer I
    }
    ? I
    : never
  : DefaultSchemaTableNameOrOptions extends keyof DefaultSchema["Tables"]
    ? DefaultSchema["Tables"][DefaultSchemaTableNameOrOptions] extends {
        Insert: infer I
      }
      ? I
      : never
    : never

export type TablesUpdate<
  DefaultSchemaTableNameOrOptions extends
    | keyof DefaultSchema["Tables"]
    | { schema: keyof DatabaseWithoutInternals },
  TableName extends (DefaultSchemaTableNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"]
    : never) = never,
> = DefaultSchemaTableNameOrOptions extends {
  schema: keyof DatabaseWithoutInternals
}
  ? DatabaseWithoutInternals[DefaultSchemaTableNameOrOptions["schema"]]["Tables"][TableName] extends {
      Update: infer U
    }
    ? U
    : never
  : DefaultSchemaTableNameOrOptions extends keyof DefaultSchema["Tables"]
    ? DefaultSchema["Tables"][DefaultSchemaTableNameOrOptions] extends {
        Update: infer U
      }
      ? U
      : never
    : never

export type Enums<
  DefaultSchemaEnumNameOrOptions extends
    | keyof DefaultSchema["Enums"]
    | { schema: keyof DatabaseWithoutInternals },
  EnumName extends (DefaultSchemaEnumNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[DefaultSchemaEnumNameOrOptions["schema"]]["Enums"]
    : never) = never,
> = DefaultSchemaEnumNameOrOptions extends {
  schema: keyof DatabaseWithoutInternals
}
  ? DatabaseWithoutInternals[DefaultSchemaEnumNameOrOptions["schema"]]["Enums"][EnumName]
  : DefaultSchemaEnumNameOrOptions extends keyof DefaultSchema["Enums"]
    ? DefaultSchema["Enums"][DefaultSchemaEnumNameOrOptions]
    : never

export type CompositeTypes<
  PublicCompositeTypeNameOrOptions extends
    | keyof DefaultSchema["CompositeTypes"]
    | { schema: keyof DatabaseWithoutInternals },
  CompositeTypeName extends (PublicCompositeTypeNameOrOptions extends {
    schema: keyof DatabaseWithoutInternals
  }
    ? keyof DatabaseWithoutInternals[PublicCompositeTypeNameOrOptions["schema"]]["CompositeTypes"]
    : never) = never,
> = PublicCompositeTypeNameOrOptions extends {
  schema: keyof DatabaseWithoutInternals
}
  ? DatabaseWithoutInternals[PublicCompositeTypeNameOrOptions["schema"]]["CompositeTypes"][CompositeTypeName]
  : PublicCompositeTypeNameOrOptions extends keyof DefaultSchema["CompositeTypes"]
    ? DefaultSchema["CompositeTypes"][PublicCompositeTypeNameOrOptions]
    : never

export const Constants = {
  public: {
    Enums: {},
  },
} as const
