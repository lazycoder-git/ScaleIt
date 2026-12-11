-- Seed sample products and categories for ShopEase demo

INSERT INTO categories (name) VALUES 
('Electronics'), 
('Accessories'), 
('Audio'), 
('Wearables')
ON DUPLICATE KEY UPDATE name=name;

INSERT INTO products (name, price, description, image_url, category) VALUES
('Wireless Noise-Canceling Headphones', 199.99, 'Premium wireless over-ear headphones with active noise cancellation and 30-hour battery life.', 'https://images.unsplash.com/photo-1505740420928-5e560c06d30e?w=500&q=80', 'Audio'),
('Smart Fitness Watch v2', 149.50, 'Track heart rate, workouts, sleep, and GPS with vivid AMOLED display and water resistance.', 'https://images.unsplash.com/photo-1523275335684-37898b6baf30?w=500&q=80', 'Wearables'),
('Ergonomic Mechanical Keyboard', 89.99, 'Customizable RGB mechanical gaming keyboard with responsive tactile switches.', 'https://images.unsplash.com/photo-1587829741301-dc798b83add3?w=500&q=80', 'Accessories'),
('Precision Wireless Mouse', 49.99, 'Ultra-lightweight ergonomic mouse with hyper-fast scrolling and programmable buttons.', 'https://images.unsplash.com/photo-1527864550417-7fd91fc51a46?w=500&q=80', 'Accessories'),
('Ultra HD 4K Action Camera', 229.00, 'Waterproof 4K 60fps action cam with dual screens and optical image stabilization.', 'https://images.unsplash.com/photo-1526170375885-4d8ecf77b99f?w=500&q=80', 'Electronics'),
('Fast Charging Power Bank 20,000mAh', 39.99, 'High-capacity portable charger with 65W Power Delivery for laptops and phones.', '/static/powerbank.svg', 'Electronics')
ON DUPLICATE KEY UPDATE name=name;
