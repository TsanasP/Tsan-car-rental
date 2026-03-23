-- Enable necessary extensions
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

-- Categories Table
CREATE TABLE categories (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL UNIQUE,
    description TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);

-- Vehicles Table
CREATE TABLE vehicles (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    category_id UUID REFERENCES categories(id) ON DELETE RESTRICT,
    make TEXT NOT NULL,
    model TEXT NOT NULL,
    year INT NOT NULL,
    license_plate TEXT UNIQUE NOT NULL,
    kteo_date DATE,
    insurance_date DATE,
    leasing_date DATE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);

-- Bookings Table
CREATE TABLE bookings (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    vehicle_id UUID REFERENCES vehicles(id) ON DELETE CASCADE,
    customer_id UUID NOT NULL,
    start_date TIMESTAMPTZ NOT NULL,
    end_date TIMESTAMPTZ NOT NULL,
    fuel_level NUMERIC(5,2),
    odometer INT,
    status TEXT NOT NULL CHECK (status IN ('pending', 'confirmed', 'active', 'completed', 'cancelled')),
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW(),
    CONSTRAINT valid_dates CHECK (end_date > start_date)
);

-- Vehicle Health Table
CREATE TABLE vehicle_health (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    vehicle_id UUID REFERENCES vehicles(id) ON DELETE CASCADE,
    booking_id UUID REFERENCES bookings(id) ON DELETE SET NULL,
    inspection_date TIMESTAMPTZ DEFAULT NOW(),
    svg_damage_tags JSONB,
    notes TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- Audit Trail for bookings
CREATE TABLE booking_audit_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL,
    action TEXT NOT NULL,
    old_data JSONB,
    new_data JSONB,
    changed_by UUID,
    changed_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE OR REPLACE FUNCTION log_booking_changes()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO booking_audit_logs(booking_id, action, new_data)
        VALUES (NEW.id, 'INSERT', row_to_json(NEW));
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO booking_audit_logs(booking_id, action, old_data, new_data)
        VALUES (NEW.id, 'UPDATE', row_to_json(OLD), row_to_json(NEW));
    ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO booking_audit_logs(booking_id, action, old_data)
        VALUES (OLD.id, 'DELETE', row_to_json(OLD));
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER booking_audit_trigger
AFTER INSERT OR UPDATE OR DELETE ON bookings
FOR EACH ROW EXECUTE FUNCTION log_booking_changes();

-- Prevent Overlapping Bookings Constraint
ALTER TABLE bookings 
ADD CONSTRAINT no_overlapping_bookings
EXCLUDE USING GIST (
    vehicle_id WITH =,
    tstzrange(start_date, end_date) WITH &&
) WHERE (status NOT IN ('cancelled', 'completed'));

-- Storage Buckets
INSERT INTO storage.buckets (id, name, public) VALUES ('docs', 'docs', false) ON CONFLICT DO NOTHING;
INSERT INTO storage.buckets (id, name, public) VALUES ('media', 'media', true) ON CONFLICT DO NOTHING;

-- Enable RLS
ALTER TABLE categories ENABLE ROW LEVEL SECURITY;
ALTER TABLE vehicles ENABLE ROW LEVEL SECURITY;
ALTER TABLE bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE vehicle_health ENABLE ROW LEVEL SECURITY;

-- Admin full access
CREATE POLICY "Admin full access vehicles" ON vehicles FOR ALL USING (auth.jwt() ->> 'role' = 'admin');
CREATE POLICY "Admin full access bookings" ON bookings FOR ALL USING (auth.jwt() ->> 'role' = 'admin');
CREATE POLICY "Admin full access categories" ON categories FOR ALL USING (auth.jwt() ->> 'role' = 'admin');
CREATE POLICY "Admin full access health" ON vehicle_health FOR ALL USING (auth.jwt() ->> 'role' = 'admin');

-- Customer "insert-only" for bookings
CREATE POLICY "Customer can insert bookings" ON bookings FOR INSERT WITH CHECK (auth.uid() = customer_id);

-- Customer "read-only" for availability
CREATE POLICY "Anyone can view categories" ON categories FOR SELECT USING (true);
CREATE POLICY "Anyone can view vehicles" ON vehicles FOR SELECT USING (true);

-- Schedule pg_cron
SELECT cron.schedule(
    'check-alerts-daily',
    '0 0 * * *',
    $$
    SELECT net.http_post(
        url := coalesce(current_setting('app.settings.edge_function_url', true), '') || '/check-alerts',
        headers := jsonb_build_object('Authorization', 'Bearer ' || coalesce(current_setting('app.settings.service_role_key', true), ''))
    );
    $$
);
